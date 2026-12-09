import SwiftUI
import TempleCore

/// Subscription usage in the sidebar footer. Each agent's own CLI is asked
/// (ADR-059): Claude Code's `get_usage`, Codex's `account/rateLimits/read`,
/// `agy usage` (ADR-047). When a CLI can't be asked, Claude falls back to
/// the OAuth usage endpoint with the token Temple reads itself (ADR-035) and
/// Codex to its rollout-log snapshot (fresh as the last Codex turn). Every
/// reader returns nil on any surprise, and nil renders as NOTHING — a user
/// without a subscription (or with a changed endpoint) never sees an error,
/// just no meter.
@MainActor
public final class UsageMeterModel: ObservableObject {
    @Published private(set) var claude: ClaudeUsage?
    @Published private(set) var codex: CodexUsage?
    @Published private(set) var updatedAt: Date?
    /// When the CLAUDE numbers last actually moved. Separate from `updatedAt`,
    /// which a Codex-only success also bumps: the card needs to say how old the
    /// figures in front of you are, and a live Codex read says nothing about
    /// how long the Claude reader has been dead.
    @Published private(set) var claudeUpdatedAt: Date?
    /// True while a fetch is in flight — the card's refresh control spins.
    @Published private(set) var refreshing = false

    // MARK: Gemini (ADR-047)

    /// Gemini quota as `agy usage --json` reports it; nil until agy has
    /// answered with windows, and again once it says the sign-in has none.
    @Published private(set) var gemini: GeminiUsage?
    @Published private(set) var geminiUpdatedAt: Date?
    /// agy said it can't read its sign-in. The figures stay (they were true
    /// when read) and the card says how to sign in again.
    @Published private(set) var geminiSignedOut = false
    @Published private(set) var geminiMissedRefreshes = 0
    /// The agy to ask, or nil while none is known to run (detection pending,
    /// not installed). `AppModel` answers from the toolchain; the default
    /// keeps tests from ever running a real agy.
    var geminiAgyPath: @MainActor () -> String? = { nil }
    /// A click found no agy to ask: look again, in case the one there was
    /// replaced (an in-place upgrade past the version gate). What it finds
    /// arrives through `toolchainChanged()`.
    var geminiLookAgain: @MainActor () -> Void = {}
    var geminiFetch: @Sendable (_ agyPath: String) async -> GeminiUsageReader.Outcome = { path in
        // A dispatch queue, not the cooperative pool: the read blocks for as
        // long as agy takes.
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async { done.resume(returning: GeminiUsageReader.read(agyPath: path)) }
        }
    }
    /// An answer that repeats until something changes (signed out, a
    /// sign-in with no windows, an agy without `usage`) slows the unattended
    /// polls to this. A click always asks, and so does a different agy.
    var geminiQuietInterval: TimeInterval = 30 * 60
    /// The floor between two clicks' reads.
    var geminiManualFloor: TimeInterval = 5
    private var geminiQuietUntil: Date = .distantPast
    private var geminiRefreshing = false
    /// A click that arrived while a read was in flight: one more read after it.
    private var geminiPendingManual = false
    private var geminiLastManual: Date = .distantPast
    /// The agy last seen, and a count of every change of it (to another, to
    /// none, back again). A read's answer stands only if the count has not
    /// moved since it started: A, then B, then A again is still a change.
    private var geminiSource: String?
    private var geminiSourceChanges = 0
    /// A poll found no runnable agy yet; the toolchain landing asks again.
    private var geminiWaitingForAgy = false
    private var started = false

    /// Seams for tests.
    var claudeFetch: @Sendable (_ request: ClaudeUsageSource.Request) async -> ClaudeUsageReader.Outcome = { await ClaudeUsageSource.read($0) }
    /// The rollout-log snapshot: Codex's fallback when it can't be asked.
    var codexFetch: @Sendable () async -> CodexUsage? = { CodexUsageReader.read() }
    var codexLiveFetch: @Sendable (_ request: CodexLiveUsage.Request) async -> CodexLiveUsage.Outcome = { await CodexLiveUsage.read($0) }
    /// The `claude` and `codex` Temple's sessions run, or nil while none is
    /// known. `AppModel` answers from the toolchain; the defaults keep tests
    /// from ever running a real CLI.
    var claudePath: @MainActor () -> String? = { nil }
    var codexPath: @MainActor () -> String? = { nil }
    /// False in a demo (see `CodexLiveUsage.Request.backgroundServer`).
    var codexBackgroundServer = true
    /// Whether the toolchain has reported at least once. Until it has, a nil
    /// `claudePath` means "not known yet", not "no claude": falling back then
    /// would read the sign-in in-process — the one path that can need a
    /// Keychain prompt — on every launch. So Claude waits for it.
    var toolchainReported: @MainActor () -> Bool = { true }
    private var claudeWaitingForToolchain = false

    /// Claude Code says its sign-in has no plan (an API key, another
    /// provider): no figures, and the card says why.
    @Published private(set) var claudeNoPlanLimits: NoPlanLimitsReason?
    /// Claude Code says it is not signed in.
    @Published private(set) var claudeSignedOut = false
    /// What Codex said instead of limits, when it did.
    @Published private(set) var codexNotice: CodexLiveUsage.Outcome?
    @Published private(set) var codexUpdatedAt: Date?
    /// Live Codex reads in a row that produced nothing, as for Claude.
    @Published private(set) var codexMissedRefreshes = 0
    /// False in a demo: the in-process read would read the real sign-in.
    var claudeKeychainAllowed = true

    /// Tripped by a no-credentials read, and it silences every AUTOMATIC poll
    /// from then on: the credential lookup is what raises the macOS Keychain
    /// prompt, so a user who clicked Deny (or has no login) must not be
    /// re-prompted every five minutes. Endpoint failures do NOT trip this —
    /// they never prompt, so retrying them silently is free.
    ///
    /// It is NOT a permanent death sentence, which is what it used to be. The
    /// lookup fails transiently too — the Keychain is locked, or Claude Code is
    /// mid-rotation and only its token-less stub items are readable — and a
    /// latch that only a relaunch could clear meant one unlucky poll froze the
    /// Claude figures for the life of the process. Measured in the wild: an
    /// eight-day-old app showing eight-day-old percentages, with a Codex
    /// section beside them updating normally. `manualRefresh()` clears it, so
    /// the refresh control is a real way out and not a spinning no-op.
    private(set) var claudeCredentialsMissing = false
    /// Set by a 429: no Claude reads until it passes.
    private var claudeBackoffUntil: Date = .distantPast
    /// The endpoint refused the token (401). Polling continues — it costs
    /// nothing and a new sign-in clears it — but the card must say what is
    /// actually wrong, or "Couldn't refresh" sends the user clicking a
    /// refresh control that cannot help. Cleared by the next success.
    @Published private(set) var claudeSignInStale = false
    /// A token is there but Temple may not read it without a Keychain
    /// prompt, and unattended polls never raise one. Only the explicit
    /// refresh control does, so the card must send the user there.
    @Published private(set) var claudeNeedsPermission = false

    /// The Claude number is a live endpoint hit against an API Anthropic
    /// rate-limits — poll politely: a timer plus app activation and manual
    /// clicks, each floored so no path can hammer the endpoint.
    var refreshInterval: TimeInterval = 300
    var activationFloor: TimeInterval = 120
    var manualFloor: TimeInterval = 5
    /// How long a 429 silences the Claude reader.
    var rateLimitBackoff: TimeInterval = 3600

    private var timer: Timer?
    private var activationObserver: NSObjectProtocol?
    private var lockObservers: [NSObjectProtocol] = []
    private var lastAttempt: Date = .distantPast
    /// Whether a timer poll would be seen. Each one starts a CLI now, so
    /// none runs while Temple is hidden or the screen is locked; coming back
    /// reads at once, through activation or the unlock observer. Asked when
    /// the poll fires, so a launch into a locked session counts too.
    var timerPollWanted: @MainActor () -> Bool = { !(NSApp?.isHidden ?? false) }
    var screenLocked: @MainActor () -> Bool = { UsageMeterModel.screenIsLocked() }

    static func screenIsLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    public init() {}

    public func start() {
        started = true
        // Idempotent: RootView's `onAppear` is not once-per-launch (SwiftUI
        // re-runs it when the root view is rebuilt, e.g. the window is closed
        // and reopened), and a second call used to stack a second timer and a
        // second activation observer on top of the first — every poll then hit
        // the endpoint twice. Re-entry still refreshes, floored like activation.
        guard timer == nil else {
            refreshIfIdle(floor: activationFloor)
            return
        }
        refreshIfIdle(floor: activationFloor)   // launch: lastAttempt is distantPast
        timer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard self.timerPollWanted() else {
                    UsageLog.info("refresh: skipped, Temple is hidden or the screen is locked")
                    return
                }
                self.refreshIfIdle(floor: 0, fromTimer: true)
            }
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshIfIdle(floor: self?.activationFloor ?? 0) }
        }
        lockObservers = [
            DistributedNotificationCenter.default().addObserver(
                forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.refreshIfIdle(floor: self?.activationFloor ?? 0) }
            },
        ]
    }

    /// An unattended refresh: skipped while one is already in flight, and
    /// floored so no path can hammer the endpoint.
    ///
    /// Both checks run when the task EXECUTES, not when it is queued. Queued
    /// checks let two calls in the same main-actor turn — a window rebuild
    /// landing on top of launch — each pass a test against state neither has
    /// had the chance to move yet, and two overlapping fetches are not merely
    /// wasteful: they finish in either order, so an older reading can land on
    /// top of a newer one, and a `.noCredentials` from the loser can latch the
    /// breaker over the winner's success.
    private func refreshIfIdle(floor: TimeInterval, fromTimer: Bool = false) {
        Task { @MainActor [weak self] in
            guard let self, !self.refreshing,
                  Date().timeIntervalSince(self.lastAttempt) > floor else { return }
            // No unattended read while the screen is locked, whatever asked
            // for it (launch, the toolchain, the timer): unlocking reads.
            guard !self.screenLocked() else {
                UsageLog.info("refresh: skipped, the screen is locked")
                return
            }
            await self.refreshNow(interactive: false, fromTimer: fromTimer)
        }
    }

    /// The toolchain changed: ask now if a poll found no agy, or the agy
    /// to ask is no longer the one asked last.
    public func toolchainChanged() {
        // A refresh in flight now sees this when it ends (see `refreshNow`).
        if claudeWaitingForToolchain, toolchainReported(), !refreshing {
            claudeWaitingForToolchain = false
            refreshIfIdle(floor: 0)
        }
        let path = geminiAgyPath()
        let changed = noteGeminiSource(path)
        // While a read runs, its end sees the change and asks again itself:
        // a read queued here as well would ask the new agy twice.
        guard started, path != nil, !geminiRefreshing, geminiWaitingForAgy || changed else { return }
        // Unattended, so not while the screen is locked: unlocking reads.
        guard !screenLocked() else { return }
        Task { await refreshGemini(manual: false) }
    }

    /// Records the agy now in effect; true if it differs from the last seen.
    /// Any change, to none included, ends the quiet interval: whatever
    /// answer earned it was about the agy before.
    @discardableResult
    private func noteGeminiSource(_ path: String?) -> Bool {
        guard path != geminiSource else { return false }
        geminiSource = path
        geminiSourceChanges += 1
        geminiQuietUntil = .distantPast
        return true
    }

    /// A click: asks agy now, whatever the quiet interval, behind its own
    /// floor and in-flight check, never Claude's. A click while a read is in
    /// flight gets one more read after it.
    func requestGemini() {
        guard Date().timeIntervalSince(geminiLastManual) > geminiManualFloor else {
            UsageLog.info("gemini usage: click floored")
            return
        }
        geminiLastManual = Date()
        guard !geminiRefreshing else {
            geminiPendingManual = true
            return
        }
        Task { await refreshGemini(manual: true) }
    }

    /// Asks agy for the Gemini quota. Its own flag, not `refreshing`: agy
    /// takes a second or two, and the Claude and Codex figures must not wait
    /// for it.
    func refreshGemini(manual: Bool) async {
        guard !geminiRefreshing else {
            if manual { geminiPendingManual = true }
            return
        }
        let path = geminiAgyPath()
        noteGeminiSource(path)
        guard let path else {
            geminiWaitingForAgy = true
            // Figures on screen whose agy is gone (uninstalled, a Command
            // now known broken) are aging like any unrefreshed reading.
            if gemini != nil { geminiMissedRefreshes += 1 }
            if manual { geminiLookAgain() }
            return
        }
        geminiWaitingForAgy = false
        if !manual, Date() < geminiQuietUntil {
            geminiMissedRefreshes += 1
            return
        }
        geminiRefreshing = true
        let changesAtStart = geminiSourceChanges
        let outcome = await geminiFetch(path)
        geminiRefreshing = false
        noteGeminiSource(geminiAgyPath())
        let superseded = geminiSourceChanges != changesAtStart
        // One follow-up at most, chosen here: a click's if one waited (it
        // ignores the quiet interval), else an unattended read for an agy
        // that changed while this one ran.
        defer {
            let manualNext = geminiPendingManual
            geminiPendingManual = false
            if manualNext || (superseded && started) {
                Task { await self.refreshGemini(manual: manualNext) }
            }
        }
        // Settings or detection moved to another agy while this one ran: its
        // answer is about the old one, maybe another account.
        guard !superseded else {
            UsageLog.info("gemini usage: the agy changed during the read; its answer dropped")
            return
        }
        let quiet = { self.geminiQuietUntil = Date().addingTimeInterval(self.geminiQuietInterval) }
        switch outcome {
        case .usage(let usage):
            gemini = usage
            geminiUpdatedAt = Date()
            geminiMissedRefreshes = 0
            geminiQuietUntil = .distantPast
            if geminiSignedOut {
                geminiSignedOut = false
                UsageLog.notice("gemini usage: agy is signed in again")
            }
            UsageLog.info("gemini usage: ok — \(Self.summary(usage))")
        case .notSignedIn:
            geminiMissedRefreshes += 1
            quiet()
            if !geminiSignedOut {
                geminiSignedOut = true
                UsageLog.notice("gemini usage: agy can't read its sign-in; polling every \(Int(self.geminiQuietInterval / 60)) minutes")
            }
        case .noQuotaWindows:
            // Not a stale reading but a different account: figures from an
            // earlier sign-in would be someone else's numbers.
            if gemini != nil { UsageLog.notice("gemini usage: agy's sign-in has no 5-hour or weekly windows; meter hidden") }
            gemini = nil
            geminiUpdatedAt = nil
            geminiSignedOut = false
            quiet()
            UsageLog.info("gemini usage: no 5-hour or weekly windows for agy's sign-in (a Google Workspace account has none)")
        case .unsupported(let reason):
            geminiMissedRefreshes += 1
            quiet()
            UsageLog.info("gemini usage: \(reason); asking again in \(Int(self.geminiQuietInterval / 60)) minutes")
        case .failed(let reason):
            geminiMissedRefreshes += 1
            UsageLog.info("gemini usage: \(reason); keeping the last reading")
        }
    }

    /// Click-to-refresh: the meter exists because its user checks usage all
    /// day, and "the number, now" needs a mouse route. Floored, not free.
    ///
    /// `retryingCredentials` is the escape hatch from the no-credentials
    /// breaker, and ONLY the explicit refresh control passes it. Opening the
    /// card is a navigation gesture that happens to refresh on the way in; if
    /// it also retried the lookup, a user who denied the Keychain prompt would
    /// be asked again every time they looked at their usage, which is the exact
    /// nagging the breaker exists to stop. The button says "Refresh now" and is
    /// sitting right next to the line explaining that the numbers are stale, so
    /// that is where a prompt belongs.
    ///
    /// The 429 backoff survives both: that one is the server telling us to
    /// stop, and clicking harder is the wrong answer.
    public func manualRefresh(retryingCredentials: Bool = false) {
        // Re-arm before the floor check: the click re-arms the reader even on
        // the clicks that are too soon to spend a request on.
        if retryingCredentials { claudeCredentialsMissing = false }
        // Gemini has its own floor and in-flight check: a click that is too
        // soon for Claude must still reach it.
        requestGemini()
        // The floor keeps a click from hammering the endpoint. It must not
        // keep the one click that can ask for Keychain permission from
        // asking: opening the card refreshes on the way in, and the button
        // is right there — a click seconds later that silently did nothing
        // would read as the button being broken. In-flight exclusion and
        // the 429 backoff still apply.
        let since = Date().timeIntervalSince(lastAttempt)
        guard since > manualFloor || retryingCredentials else {
            // Every dropped click is a line: a meter that "does nothing
            // when I click" has to be explicable from the file.
            UsageLog.info("manual refresh: floored, \(Int(since))s since the last attempt")
            return
        }
        Task { await refreshNow(interactive: retryingCredentials, includeGemini: false) }
    }

    /// A permission click that arrived mid-refresh, to run once it ends.
    private var pendingInteractiveRefresh = false
    /// Whether the refresh in flight may itself raise the prompt.
    private var refreshingInteractively = false

    /// `interactive`: the Keychain prompt may be raised. Only the explicit
    /// refresh control passes true (see `manualRefresh`).
    /// `includeGemini`: start an unattended Gemini read too. A click asks
    /// Gemini itself (`requestGemini`), so its refresh passes false.
    /// `fromTimer`: the five-minute poll, which paces the setup-token read.
    func refreshNow(interactive: Bool = false, includeGemini: Bool = true, fromTimer: Bool = false) async {
        // The guard lives where the work starts, not where it was queued:
        // two calls in one turn would otherwise both pass a check against
        // state neither has moved yet.
        guard !refreshing else {
            // The one click that may ask for permission must not be lost to
            // a poll that happens to be in flight: it runs when that ends.
            // Decided here, not where the click was queued, so the outcome
            // does not depend on which task the scheduler ran first.
            if interactive, !refreshingInteractively {
                pendingInteractiveRefresh = true
                UsageLog.info("manual refresh: a refresh is in flight; the interactive one runs after it")
            } else {
                // A second click while the prompt is already up is not a
                // request for a second prompt.
                UsageLog.info("refresh: another is in flight; dropped")
            }
            return
        }
        // An interactive refresh IS the retry of credentials: it re-arms the
        // breaker itself, because a poll that ran between the click and now
        // may have tripped it again.
        if interactive { claudeCredentialsMissing = false }
        lastAttempt = Date()
        refreshing = true
        refreshingInteractively = interactive
        defer {
            refreshing = false
            refreshingInteractively = false
            if pendingInteractiveRefresh {
                pendingInteractiveRefresh = false
                Task { await self.refreshNow(interactive: true, includeGemini: false) }
            } else if claudeWaitingForToolchain, toolchainReported() {
                // The toolchain reported while this refresh ran without it.
                claudeWaitingForToolchain = false
                self.refreshIfIdle(floor: 0)
            }
        }
        if includeGemini { Task { await self.refreshGemini(manual: false) } }
        // Each provider shows its answer as soon as it has one: a slow Codex
        // read must not hold Claude's figures back, nor a Keychain prompt
        // Codex's.
        async let claudeShown = refreshClaude(interactive: interactive, fromTimer: fromTimer)
        async let codexShown = refreshCodex()
        let (newClaude, newCodex) = await (claudeShown, codexShown)
        if newClaude || newCodex { updatedAt = Date() }
    }

    /// True when it put new Claude figures on screen.
    private func refreshClaude(interactive: Bool, fromTimer: Bool) async -> Bool {
        var newClaude: ClaudeUsage?
        var claudeAsked = true
        let path = claudePath()
        if claudeCredentialsMissing, path == nil {
            // The breaker (ADR-035) holds back the in-process read only; with
            // a claude to ask, it is asked regardless. A skipped poll is
            // still a miss: nothing failing must not hide rotting figures.
            UsageLog.info("claude: skipped, waiting for the refresh control (no credentials or no permission)")
        } else if Date() < claudeBackoffUntil {
            UsageLog.info("claude: skipped, rate-limit backoff until \(self.claudeBackoffUntil)")
        } else if path == nil, !toolchainReported() {
            claudeAsked = false
            claudeWaitingForToolchain = true
            UsageLog.info("claude: skipped, waiting for the toolchain to find claude")
        } else {
        let outcome = await claudeFetch(ClaudeUsageSource.Request(
            interactive: interactive, claudePath: path,
            allowKeychain: claudeKeychainAllowed && !claudeCredentialsMissing,
            keychainHeldByBreaker: claudeKeychainAllowed && claudeCredentialsMissing, paceSetupToken: fromTimer))
        // Any answer from the endpoint proves the credentials were read:
        // permission is no longer the problem, whatever the answer was.
        if claudeNeedsPermission, outcome.credentialsWereRead {
            claudeNeedsPermission = false
            UsageLog.notice("claude usage: keychain access granted")
        }
        // What Claude Code said about its sign-in stands until it says
        // something else: a skipped or failed read is no news.
        // The in-process read is not Claude Code's word: its figures never
        // overrule what the CLI said about its own sign-in.
        let fromClaudeCode: Bool
        if case .usage(let usage) = outcome { fromClaudeCode = usage.source != .endpoint } else { fromClaudeCode = false }
        switch outcome {
        case .signedOut: claudeNoPlanLimits = nil
        case .usage where fromClaudeCode: claudeNoPlanLimits = nil
        default: break
        }
        switch outcome {
        case .noPlanLimits: claudeSignedOut = false
        case .usage where fromClaudeCode: claudeSignedOut = false
        default: break
        }
        // Figures from the CLI make the fallback's breaker moot: re-arm it.
        // An unattended fallback never prompts, so this cannot cause one.
        if case .usage(let usage) = outcome, usage.source != .endpoint, claudeCredentialsMissing {
            claudeCredentialsMissing = false
            UsageLog.info("claude usage: read by claude; the fallback may run again")
        }
        switch outcome {
        case .usage(let usage):
            newClaude = usage
            UsageLog.info("claude usage: ok — \(Self.summary(usage))")
            if claudeSignInStale {
                claudeSignInStale = false
                UsageLog.notice("claude usage: sign-in accepted again")
            }
        case .noPlanLimits(let reason):
            // Not stale figures but no plan: whatever was shown belonged
            // to another sign-in.
            if claudeNoPlanLimits != reason {
                UsageLog.notice("claude usage: claude's sign-in has no plan limits (\(reason == .apiKey ? "an API key" : "another provider")); meter hidden")
            }
            claudeNoPlanLimits = reason
            claudeSignInStale = false
            clearClaudeFigures()
        case .signedOut:
            if !claudeSignedOut { UsageLog.notice("claude usage: claude is signed out; meter hidden until it signs in") }
            claudeSignedOut = true
            claudeSignInStale = false
            clearClaudeFigures()
        case .unauthorized:
            // Transitions log at notice — the persisted level — so the
            // first refusal is still on disk days later; a repeat is info.
            if claudeSignInStale {
                UsageLog.info("claude usage: 401 again; still waiting for a new sign-in")
            } else {
                claudeSignInStale = true
                UsageLog.notice("claude usage: 401 — the token was rejected; a new Claude Code sign-in is needed")
            }
        case .needsPermission:
            // Same breaker as no credentials — unattended polls must not
            // keep asking — but a different line on the card, because
            // the fix is one click away rather than a sign-in.
            claudeCredentialsMissing = true
            if !claudeNeedsPermission {
                claudeNeedsPermission = true
                UsageLog.notice("claude usage: the keychain item needs a prompt; automatic polls suspended until the refresh control asks")
            }
        case .noCredentials:
            claudeCredentialsMissing = true
            // Nothing to grant permission for any more (signed out).
            claudeNeedsPermission = false
            // Every one of these paths leaves stale numbers on screen, and
            // without a log the only symptom is a percentage that quietly
            // stops moving — which is exactly how this went unnoticed for
            // eight days. One line each makes it a `log show` away.
            UsageLog.notice("claude usage: no credentials; automatic polls suspended until a manual refresh")
        case .rateLimited:
            claudeBackoffUntil = Date().addingTimeInterval(rateLimitBackoff)
            UsageLog.info("claude usage: rate limited; backing off \(self.rateLimitBackoff)s")
        case .notAsked:
            // Deliberate (a paced setup-token, a demo's fallback): the
            // figures are as fresh as allowed, not a miss.
            claudeAsked = false
        case .fallbackHeld:
            // The breaker held the fallback back: a miss, as a skipped poll is.
            break
        case .endpointFailure(let status):
            let what = status.map { "HTTP \($0)" + ($0 == 200 ? " (body did not parse)" : "") } ?? "no answer"
            UsageLog.info("claude usage: \(what); keeping the last reading")
        }
        }
        // Keep the last good reading through a transient failure; only a
        // fresh success moves the numbers (or reveals the meter at all).
        if let newClaude {
            claude = newClaude
            claudeUpdatedAt = Date()
            claudeMissedRefreshes = 0
            return true
        }
        if claudeAsked, claudeNoPlanLimits == nil, !claudeSignedOut {
            claudeMissedRefreshes += 1
        }
        return false
    }

    /// True when it put new Codex figures on screen.
    private func refreshCodex() async -> Bool {
        let request = CodexLiveUsage.Request(codexPath: codexPath(), backgroundServer: codexBackgroundServer)
        let answer = await Self.readCodex(request, live: codexLiveFetch, snapshot: codexFetch)
        return applyCodex(answer)
    }

    private func clearClaudeFigures() {
        claude = nil
        claudeUpdatedAt = nil
        claudeMissedRefreshes = 0
        claudeNeedsPermission = false
    }

    /// What one refresh learned about Codex: Codex's own answer, or, when it
    /// could not be asked, the snapshot in its logs.
    enum CodexAnswer: Sendable {
        case live(CodexLiveUsage.Outcome)
        case snapshot(CodexUsage?, liveFailure: String)
    }

    private nonisolated static func readCodex(
        _ request: CodexLiveUsage.Request,
        live: @Sendable (CodexLiveUsage.Request) async -> CodexLiveUsage.Outcome,
        snapshot: @Sendable () async -> CodexUsage?
    ) async -> CodexAnswer {
        let outcome = await live(request)
        guard case .failed(let reason) = outcome else { return .live(outcome) }
        return .snapshot(await snapshot(), liveFailure: reason)
    }

    /// True when it put new figures on screen.
    private func applyCodex(_ answer: CodexAnswer) -> Bool {
        switch answer {
        case .live(.usage(let usage)):
            if codexNotice != nil { UsageLog.notice("codex usage: limits are back") }
            codexNotice = nil
            codex = usage
            codexUpdatedAt = Date()
            codexMissedRefreshes = 0
            UsageLog.info("codex usage: ok — \(Self.summary(usage))")
            return true
        case .live(let notice):
            // Signed out, an API key, a provider without plan limits: the
            // figures on screen were another sign-in's.
            if codexNotice != notice { UsageLog.notice("codex usage: \(Self.describe(notice)); meter hidden") }
            codexNotice = notice
            codex = nil
            codexUpdatedAt = nil
            codexMissedRefreshes = 0
            return false
        case .snapshot(let snapshot, let reason):
            // What Codex said about its sign-in stands until Codex says
            // otherwise: a failed read is no evidence of a new sign-in, and
            // an old snapshot may be the previous account's.
            if let notice = codexNotice {
                UsageLog.info("codex usage: \(reason); still \(Self.describe(notice))")
                return false
            }
            // A live reading on screen is fresher than any snapshot: keep it,
            // and let the miss count say when it stopped being live.
            if codex?.live == true {
                codexMissedRefreshes += 1
                UsageLog.info("codex usage: \(reason); keeping the last live reading")
                return false
            }
            if let snapshot {
                codex = snapshot
                codexUpdatedAt = Date()
                if reason != "no codex to ask" { UsageLog.info("codex usage: \(reason); showing the last turn's snapshot") }
                return true
            }
            return false
        }
    }

    nonisolated static func describe(_ outcome: CodexLiveUsage.Outcome) -> String {
        switch outcome {
        case .usage: return "limits"
        case .spendOnly: return "its provider reports spend, not plan limits"
        case .signedOut: return "codex is signed out"
        case .noPlanLimits(.apiKey): return "codex uses an API key, which has no plan limits"
        case .noPlanLimits(.otherProvider(_)): return "codex uses a provider without plan limits"
        case .failed(let reason): return reason
        }
    }

    /// As `claudeStaleSince`, for a live Codex reading. A snapshot carries
    /// its own as-of line instead.
    var codexStaleSince: Date? {
        guard let codex, codex.live,
              codexMissedRefreshes >= Self.staleAfterMissedRefreshes else { return nil }
        return codexUpdatedAt
    }

    /// Refreshes in a row that produced no Claude reading — counting the ones
    /// that never even asked, because the breaker was tripped or a 429 backoff
    /// was still running.
    ///
    /// Counting the skipped ones is the whole point. The eight-day bug failed
    /// zero times: after the latch, nothing was ever attempted, so a counter of
    /// *failures* would have sat at 1 forever while the numbers rotted. What
    /// the user cares about is not whether a request failed, it is whether the
    /// figures in front of them moved.
    @Published private(set) var claudeMissedRefreshes = 0

    /// Three in a row before the card says anything: one hiccup stays quiet, a
    /// reader that has actually stopped does not.
    static let staleAfterMissedRefreshes = 3

    /// When the on-screen Claude figures were read, once enough refreshes have
    /// come and gone without moving them; nil while they are current.
    ///
    /// The meter's whole failure mode is silence — a dead reader and a healthy
    /// one look identical, because a percentage that isn't moving is also what
    /// "you haven't used any" looks like. Codex has always carried its as-of
    /// line (its numbers are a snapshot by nature); Claude claimed to be live
    /// and had no way to say when it stopped being live.
    ///
    /// Deliberately counted, not timed. A `Date()` comparison read during view
    /// evaluation goes true at a moment nothing publishes, so an open card
    /// would keep its silence until some unrelated change redrew it.
    var claudeStaleSince: Date? {
        guard claude != nil,
              claudeMissedRefreshes >= Self.staleAfterMissedRefreshes else { return nil }
        return claudeUpdatedAt
    }

    /// One line's worth of a reading, for the log: every fetch leaves a
    /// record, successes included, or a trail with only failures in it
    /// cannot say when the meter last worked.
    static func summary(_ usage: ClaudeUsage) -> String {
        var parts: [String] = []
        if let w = usage.fiveHour { parts.append("5h \(Int(w.pct.rounded()))%") }
        if let w = usage.weekly { parts.append("weekly \(Int(w.pct.rounded()))%") }
        for s in usage.scoped { parts.append("\(s.label) \(Int(s.pct.rounded()))%") }
        if let c = usage.creditsPct { parts.append("credits \(Int(c.rounded()))%") }
        return parts.isEmpty ? "no windows in the reply" : parts.joined(separator: ", ")
    }

    static func summary(_ usage: CodexUsage) -> String {
        var parts: [String] = []
        if let w = usage.fiveHour { parts.append("5h \(Int(w.pct.rounded()))%") }
        if let w = usage.weekly { parts.append("weekly \(Int(w.pct.rounded()))%") }
        return parts.joined(separator: ", ")
    }

    static func summary(_ usage: GeminiUsage) -> String {
        let parts = usage.groups.flatMap { group in
            [group.fiveHour.map { "\(group.name) 5h \(Int($0.pct.rounded()))%" },
             group.weekly.map { "\(group.name) weekly \(Int($0.pct.rounded()))%" }].compactMap { $0 }
        }
        return parts.joined(separator: ", ")
    }

    /// As `claudeStaleSince`, for the Gemini figures. A quiet poll counts:
    /// what matters is whether the numbers moved.
    var geminiStaleSince: Date? {
        guard gemini != nil, !geminiSignedOut,
              geminiMissedRefreshes >= Self.staleAfterMissedRefreshes else { return nil }
        return geminiUpdatedAt
    }

    // MARK: What the footer shows

    /// How close Claude is to ANY wall — five-hour, weekly, or a scoped
    /// (per-model) window. The glanceable number is the most constrained one.
    var claudeHeadlinePct: Int? {
        guard let claude else { return nil }
        let windows = [claude.fiveHour?.pct, claude.weekly?.pct]
            + claude.scoped.map { $0.pct }
        guard let worst = windows.compactMap({ $0 }).max() else { return nil }
        return Int(worst.rounded())
    }

    var codexHeadlinePct: Int? {
        guard let codex else { return nil }
        let windows = [codex.fiveHour?.pct, codex.weekly?.pct]
        guard let worst = windows.compactMap({ $0 }).max() else { return nil }
        return Int(worst.rounded())
    }

    /// The most constrained window of the groups the card shows.
    var geminiHeadlinePct: Int? {
        Self.geminiWinningWindow(gemini).map { Int($0.pct.rounded()) }
    }

    static func geminiWinningWindow(_ gemini: GeminiUsage?) -> (groupTitle: String, windowName: String, pct: Double)? {
        guard let gemini else { return nil }
        let candidates: [(groupTitle: String, windowName: String, pct: Double)] = gemini.shownGroups.flatMap { group in
            [("5-hour", group.fiveHour?.pct), ("weekly", group.weekly?.pct)].compactMap { name, pct in
                pct.map { (group.name, name, $0) }
            }
        }
        return candidates.max { $0.pct < $1.pct }
    }

    /// The footer meter's tooltip: which limit each of its numbers is. The
    /// footer shows one number an agent, the most-used of its limits, and
    /// "41%" alone did not say whether that was the five-hour or the weekly
    /// one (UX audit, 2026-12). A tooltip, not a label: the footer stays a
    /// glance (no words where nothing is wrong).
    var headlineHelp: String? {
        Self.headlineHelp(claude: claude, codex: codex, gemini: gemini)
    }

    static func headlineHelp(claude: ClaudeUsage?, codex: CodexUsage?, gemini: GeminiUsage?) -> String? {
        var lines: [String] = []
        if let claude {
            let windows: [(String, Double?)] = [("5-hour", claude.fiveHour?.pct), ("weekly", claude.weekly?.pct)]
                + claude.scoped.map { ($0.label, $0.pct) }
            if let win = windows.compactMap({ n, p in p.map { (n, $0) } }).max(by: { $0.1 < $1.1 }) {
                lines.append("Claude: \(Int(win.1.rounded()))% of \(win.0) limit used")
            }
        }
        if let codex {
            let windows: [(String, Double?)] = [("5-hour", codex.fiveHour?.pct), ("weekly", codex.weekly?.pct)]
            if let win = windows.compactMap({ n, p in p.map { (n, $0) } }).max(by: { $0.1 < $1.1 }) {
                lines.append("Codex: \(Int(win.1.rounded()))% of \(win.0) limit used")
            }
        }
        if let gemini, let win = geminiWinningWindow(gemini) {
            let pct = Int(win.pct.rounded())
            let subject = gemini.shownGroups.count > 1 ? "Antigravity (\(win.groupTitle))" : "Antigravity"
            lines.append("\(subject): \(pct)% of \(win.windowName) limit used")
        }
        guard !lines.isEmpty else { return nil }
        return (lines + ["Click to see all limits."]).joined(separator: "\n")
    }

    /// The name of the most-used window, the one a headline number is.
    static func mostUsed(_ windows: [(name: String, pct: Double?)]) -> String? {
        windows.compactMap { window in window.pct.map { (window.name, $0) } }
            .max { $0.1 < $1.1 }?.0
    }

    /// Tooltip for the Claude segment: one window per line, headline first.
    var claudeBreakdown: String? {
        guard let claude else { return nil }
        let plan = claude.plan.map { " (\($0))" } ?? ""
        var lines = ["Claude\(plan)"]
        if let window = claude.fiveHour { lines.append("5-hour window: \(Int(window.pct.rounded()))%") }
        if let window = claude.weekly { lines.append("Weekly: \(Int(window.pct.rounded()))%") }
        for scope in claude.scoped {
            lines.append("\(scope.label): \(Int(scope.pct.rounded()))%")
        }
        if let credits = claude.creditsPct {
            lines.append("Extra-usage credits: \(Int(credits.rounded()))%")
        }
        return lines.joined(separator: "\n")
    }

    /// Tooltip for the Codex segment, with the snapshot's freshness — its
    /// numbers only move when Codex itself runs a turn.
    var codexBreakdown: String? {
        guard let codex else { return nil }
        let plan = CodexPlanName.label(for: codex.plan).map { " (\($0))" } ?? ""
        var lines = ["Codex\(plan)"]
        if let window = codex.fiveHour { lines.append("5-hour window: \(Int(window.pct.rounded()))%") }
        if let window = codex.weekly { lines.append("Weekly: \(Int(window.pct.rounded()))%") }
        if !codex.live, let captured = codex.capturedAt {
            lines.append("As of the last Codex turn, \(RelativeTime.string(from: captured))")
        }
        return lines.joined(separator: "\n")
    }

    deinit {
        timer?.invalidate()
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
        for observer in lockObservers {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
    }
}
