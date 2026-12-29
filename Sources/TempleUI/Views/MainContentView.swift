import SwiftUI
import TempleCore

/// The right pane: the active tab's terminal (or Settings, History or the Board), or the launcher when
/// nothing is open (UX §Main content). The per-project tab strip lives in the
/// native title-bar band as a titlebar ACCESSORY, not a toolbar item — an item
/// wider than the band overflows all-or-nothing into the `»` menu. The installer
/// is this pane's background so the strip's leading edge tracks the sidebar
/// divider live (see TitlebarTabStrip.swift).
struct MainContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        content
            // Exactly the detail area, never the content's size. Without the
            // zero minimums a flexible frame grows to a child taller than the
            // pane and is centred on it, so its top edge, and the divider
            // drawn there, rode up into the band: Home with the launcher's
            // Recent list at 900 x 652 put the line through the chip labels.
            // The band itself never moved (TitleBandHeightTests).
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .background(TitlebarTabStripInstaller())
            .overlay(alignment: model.openSessions.activeTab?.kind == .session ? .top : .bottom) { MissedMessages(board: model.board) }
            .modifier(PageFrame(tabs: !model.openSessions.visibleTabs.isEmpty,
                                sidebar: model.sidebarColumn))
    }

    @ViewBuilder
    private var content: some View {
        if let active = model.openSessions.activeTab {
            switch active.kind {
            case .settings:
                SettingsView(settings: model.settings)
            case .history:
                HistoryTabView(history: model.history)
            case .board:
                BoardView(board: model.board)
            case .session:
                terminal(for: active)
            }
        } else {
            LauncherView()
        }
    }

    private func terminal(for tab: SessionTab) -> some View {
        // Subscribe even before a surface exists: preparation can fail first.
        SessionTerminalView(tab: tab)
            .id(tab.id)
    }

}

/// A session's terminal, with a header that appears if the agent failed to launch.
private struct SessionTerminalView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var tab: SessionTab
    @Environment(\.undoManager) private var undoManager

    /// Resume anyway, or Start a new session for a pending Codex session:
    /// asked in a sheet that names the command to stop the original.
    @State private var confirmation: RemoteConfirmation?
    /// The failed launch's command is showing (it is a click away unless
    /// the command itself is what failed).
    @State private var showsFailedCommand = false

    var body: some View {
        VStack(spacing: 0) {
            if model.tabHostWasRemoved(tab) {
                // Its host was removed from Temple: said at once, in place of
                // every other header (Reconnect can't work until it is back).
                let state = RemoteTabController.removedHostTab(tab.remote)
                notice(symbol: "exclamationmark.triangle", text: RemoteCopy.hostRemoved(displayHost, tab: state),
                       stillRunning: state != .other) {
                    Button(RemoteCopy.openHostsInSettings) { model.openSessions.openSettingsAtHosts() }
                } dismiss: {
                    EmptyView()
                }
            } else if let remote = tab.remote {
                // A tab on a host shows its own headers only: its ssh ending
                // is not its agent ending (checking, stopping: nothing yet).
                if remote.phase == .connected, remote.stillConnecting {
                    notice(symbol: "hourglass", text: RemoteCopy.stillConnecting(displayHost)) {
                        EmptyView()
                    } dismiss: {
                        Button(RemoteCopy.cancelConnecting) { model.openSessions.remoteTabs.cancelConnect(tab) }
                            .help(RemoteCopy.cancelConnectingHelp)
                    }
                } else if let header = RemoteHeader.make(remote.phase) { remoteHeader(header) }
                // A new Codex session Temple has not identified yet asks,
                // while it runs, whether one of its candidates is it.
                if remote.phase == .connected, tab.sessionID == nil,
                   !remote.suggestions.isEmpty || remote.identityNote != nil {
                    question(remote).band()
                }
                // Temple said yes on its own to the lone candidate.
                if remote.phase == .connected, remote.linkedOnItsOwn, tab.sessionID != nil,
                   let note = remote.identityNote {
                    notice(symbol: "link", text: note) {
                        EmptyView()
                    } dismiss: {
                        EmptyView()
                    }
                }
            } else if let asked = tab.alreadyRunning {
                alreadyRunning(asked.check)
            } else if case .exited(let status) = tab.activity {
                launchFailure(status: status)
            }
            // Opened from another Temple's row that has a tab for it there:
            // said once, never a gate (a session may run in two places).
            if let note = tab.peerTabNote, tab.alreadyRunning == nil {
                notice(symbol: "rectangle.on.rectangle", text: note) {
                    EmptyView()
                } dismiss: {
                    Button("OK") { tab.peerTabNote = nil }
                }
            }
            if let remote = tab.remote, remote.phase == .endedPending {
                // tmux's exit leaves the client's screen as it was before
                // tmux drew (blank), and the pane's last screen is not kept:
                // one line says so where the terminal was, never a blank pane.
                endedScreen
            } else if let surface = tab.surface {
                TerminalSurfaceHost(surface: surface)
                    // The representable only mounts in makeNSView: a surface
                    // replaced within one update (Restart) must be a new view.
                    .id(ObjectIdentifier(surface))
                    // ⌘F. Floats over the terminal's top-right corner, so the
                    // surface keeps its size and the agent's prompt line, at
                    // the bottom, stays clear of it.
                    .overlay(alignment: .topTrailing) {
                        VStack(alignment: .trailing, spacing: 0) {
                            TerminalFindOverlay(find: tab.find,
                                                note: tab.host.isLocal ? nil : RemoteCopy.findNote(displayHost))
                            if let note = tab.linkNote {
                                TerminalNote(headline: note.headline, detail: note.detail, detailLines: 6) { tab.linkNote = nil }
                            }
                            // Files dropped or pasted onto a tab on a host.
                            if let failure = tab.fileCopyFailures.first {
                                FileCopyNote(status: failure, host: displayHost) {
                                    tab.fileCopyFailures.removeAll { $0.id == failure.id }
                                }
                            }
                            if let copy = tab.fileCopy {
                                FileCopyNote(status: copy, host: displayHost) {}
                            }
                        }
                    }
            } else {
                Color.clear.onAppear {
                    guard tab.launchPreparationError == nil, tab.remote == nil, tab.alreadyRunning == nil else { return }
                    model.openSessions.activate(tabID: tab.id)
                }
            }
        }
        .sheet(item: $confirmation) { confirmation in
            RemoteConfirmationSheet(confirmation: confirmation, host: tab.host.rawValue, agent: tab.agent,
                                    stopCommand: model.openSessions.remoteTabs.stopCommand(tab)) {
                switch confirmation {
                case .resumeAnyway: model.openSessions.remoteTabs.resumeAnyway(tab)
                case .startNewPending: model.openSessions.remoteTabs.startNewPending(tab)
                }
            }
            .remoteSheet(model)
        }
        // The question goes with the state it was asked in: the host stopped
        // answering, or answered, while the sheet was up.
        .onChange(of: tab.remote?.phase) { _, phase in
            if case .unknown? = phase { return }
            confirmation = nil
        }
    }

    /// The session runs already, or Temple couldn't tell: nothing was
    /// started, and the person says (ADR-069).
    private func alreadyRunning(_ check: RunningCheck) -> some View {
        var text = RemoteCopy.runningUnchecked(tab.host)
        var reason: String?
        switch check {
        case .running(let place): text = RemoteCopy.alreadyRunning(place, host: tab.host)
        case .unknown(let why): reason = why
        case .notSeen: break
        }
        return VStack(spacing: 0) {
            notice(symbol: "questionmark.circle", text: text) {
                Button(RemoteCopy.checkAgainButton) { model.openSessions.checkRunningAgain(tab) }
                    .help(RemoteCopy.checkAgainHelp)
                Button(RemoteCopy.openAnywayButton) { model.openSessions.openEvenIfRunning(tab) }
            } dismiss: {
                Button(RemoteCopy.cancelOpenButton) { model.openSessions.requestClose(tabID: tab.id) }
                    .help(RemoteCopy.cancelOpenHelp)
            }
            if let reason { diagnosticLines([reason]) }
        }
    }

    /// The candidates for a pending Codex session, each a question (never
    /// a fact) with its answers right after it, and why Temple couldn't
    /// tell when it couldn't.
    private func question(_ remote: RemoteTabState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !remote.suggestions.isEmpty {
                // Why Temple asks at all.
                Text(RemoteCopy.questionLeadIn(tab.agent))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 22)
            }
            ForEach(remote.suggestions) { suggestion in
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text(RemoteCopy.suggestionQuestion(suggestion, tabOpenedAt: tab.spawnedAt))
                        .font(.system(size: 12))
                        .textSelection(.enabled)
                    answers(to: suggestion, remote)
                    Spacer(minLength: 8)
                }
            }
            identityCaptions(remote)
        }
    }

    /// Yes and No for one candidate, as compact Temple buttons right after
    /// its question; a spinner while its yes is written.
    @ViewBuilder
    private func answers(to suggestion: RemoteSuggestion, _ remote: RemoteTabState) -> some View {
        if remote.confirming == suggestion.id {
            ProgressView().controlSize(.small)
        } else {
            HStack(spacing: 6) {
                Button(RemoteCopy.suggestionYes) { model.openSessions.remoteTabs.confirm(suggestion, in: tab) }
                    .disabled(remote.confirming != nil)
                Button(RemoteCopy.suggestionNo) { model.openSessions.remoteTabs.decline(suggestion, in: tab) }
                    .disabled(remote.confirming != nil)
            }
            .buttonStyle(.templeCompact)
        }
    }

    /// Under the question: why Temple couldn't tell, with Try again (after
    /// a refusal, or once nothing is left to ask about). How Temple could
    /// tell by itself (`--no-daemon`) is the Hosts card's note, not the
    /// tab's.
    @ViewBuilder
    private func identityCaptions(_ remote: RemoteTabState) -> some View {
        if let note = remote.identityNote {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if remote.retrying {
                    // Try again shows that it runs.
                    ProgressView().controlSize(.mini)
                    Text(RemoteCopy.checkingAgain)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else if remote.identityRefused || note == RemoteCopy.couldNotTell(tab.agent) || note == RemoteCopy.noOtherCandidate(tab.agent) {
                    Button(RemoteCopy.tryAgain) { model.openSessions.remoteTabs.retryIdentity(tab) }
                        .buttonStyle(.templeCompact)
                    if let result = remote.retryResult {
                        Text(result)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 22)
        }
    }

    /// A new Codex session that ended before Temple learned its id: one
    /// band, the question first ("Codex ended on <host> before Temple
    /// learned which session this was. Is it …?"), its answers and Start a
    /// new session after it, Discard at the trailing edge. One candidate at
    /// a time: "Not this one" brings the next. Where the sentence and its
    /// answers don't fit on one line, the sentence takes the band's width
    /// and the answers sit on a row beneath it, Discard still trailing.
    private func endedBand(_ host: String, _ remote: RemoteTabState) -> some View {
        let candidate = remote.suggestions.first
        return VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    endedSentence(host, candidate)
                    endedAnswers(host, candidate, remote)
                }
                VStack(alignment: .leading, spacing: 8) {
                    endedSentence(host, candidate)
                    endedAnswers(host, candidate, remote)
                        .padding(.leading, 22)
                }
            }
            identityCaptions(remote)
        }
        .band()
    }

    /// The ended band's question (or the fact alone, with no candidate).
    private func endedSentence(_ host: String, _ candidate: RemoteSuggestion?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(candidate.map { RemoteCopy.endedQuestion(host, agent: tab.agent, suggestion: $0) }
                 ?? RemoteCopy.endedPending(host, agent: tab.agent))
                .font(.system(size: 12))
                .textSelection(.enabled)
        }
    }

    /// The ended band's answers, leading, and Discard at the trailing edge.
    private func endedAnswers(_ host: String, _ candidate: RemoteSuggestion?, _ remote: RemoteTabState) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let candidate { answers(to: candidate, remote) }
            Button(RemoteCopy.startNewHere) { model.openSessions.remoteTabs.startNewPending(tab) }
                .buttonStyle(.templeCompact)
                .disabled(remote.confirming != nil)
            Spacer(minLength: 8)
            // No row yet: removed, never archived; Codex has already ended.
            Button(RemoteCopy.discardLabel(archives: false)) { model.openSessions.remoteTabs.discardPending(tab) }
                .help(RemoteCopy.discardHelp(archives: false))
                .buttonStyle(.neutralLink)
                .font(.system(size: 12))
                .disabled(remote.confirming != nil)
        }
    }

    /// Where an ended session's terminal was: the pane's last screen is not
    /// kept, and one line says so, at once (nothing is fetched).
    private var endedScreen: some View {
        Text(RemoteCopy.endedScreenNotKept(displayHost, agent: tab.agent))
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .padding(.leading, 36)
            .padding(.trailing, 22)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// The tab's host as its bands name it: display only, with non-breaking
    /// hyphens, so a name like masterblaster-mentes wraps whole.
    private var displayHost: String { RemoteCopy.displayHost(tab.host.rawValue) }

    /// What a remote tab's header says, by phase; nil for none.
    private enum RemoteHeader {
        case disconnected
        case unknown(String)
        case waiting(String)
        case hostRestarted
        case stopFailed(String)
        case failure
        case exitedEarly
        case decision(checked: Bool)
        case endedPending

        static func make(_ phase: RemoteTabState.Phase) -> RemoteHeader? {
            switch phase {
            case .opening, .connected, .checking, .stopping: nil
            case .disconnected: .disconnected
            case .unknown(let reason): .unknown(reason)
            case .waiting(let reason): .waiting(reason)
            case .hostRestarted: .hostRestarted
            case .stopFailed(let message): .stopFailed(message)
            case .failedToStart: .failure
            case .exitedEarly: .exitedEarly
            case .needsDecision(let checked): .decision(checked: checked)
            case .endedPending: .endedPending
            }
        }
    }

    /// Every remote band: the answers right after the sentence, as compact
    /// Temple buttons; only a dismiss-type action (Discard, Cancel) at the
    /// trailing edge. One icon per meaning: a question (the session's
    /// state or identity unknown), a connection, a failure.
    @ViewBuilder
    private func remoteHeader(_ header: RemoteHeader) -> some View {
        let host = displayHost
        switch header {
        case .failure:
            if case .exited(let status) = tab.activity { launchFailure(status: status) }
        case .exitedEarly:
            exitedEarly(host)
        case .decision(let checked):
            let archives = tab.sessionKey.map(model.discardArchives) ?? false
            notice(symbol: "questionmark.circle",
                   text: checked ? RemoteCopy.unconfirmedConversation : RemoteCopy.uncheckedConversation(host)) {
                if !checked {
                    Button(RemoteCopy.tryToResume) { model.openSessions.remoteTabs.resumeUnconfirmed(tab) }
                        .help(RemoteCopy.tryToResumeHelp(tab.agent))
                }
                Button(RemoteCopy.startNewHere) { model.openSessions.remoteTabs.startNewSession(tab) }
            } dismiss: {
                // The word is the action: removed, or archived.
                Button(RemoteCopy.discardLabel(archives: archives)) { model.openSessions.remoteTabs.discard(tab) }
                    .help(RemoteCopy.discardHelp(archives: archives))
            }
        case .endedPending:
            if let remote = tab.remote { endedBand(host, remote) }
        case .disconnected:
            notice(symbol: "bolt.horizontal.circle", text: RemoteCopy.disconnected(host)) {
                Button("Reconnect") { model.openSessions.remoteTabs.reconnect(tab) }
            } dismiss: {
                EmptyView()
            }
        case .waiting(let reason):
            VStack(spacing: 0) {
                notice(symbol: "hourglass", text: RemoteCopy.waiting(host)) {
                    Button(RemoteCopy.reconnectNowButton) { model.openSessions.remoteTabs.reconnect(tab) }
                } dismiss: {
                    EmptyView()
                }
                // Why, in ssh's words: a refused key or a changed host key
                // is not something waiting mends.
                diagnosticLines([reason])
            }
        case .hostRestarted:
            notice(symbol: "arrow.clockwise.circle", text: RemoteCopy.hostRestarted(host)) {
                Button(RemoteCopy.resumeButton) { model.openSessions.remoteTabs.reconnect(tab) }
            } dismiss: {
                EmptyView()
            }
        case .unknown(let reason):
            VStack(spacing: 0) {
                notice(symbol: "questionmark.circle", text: RemoteCopy.unknown(host, agent: tab.agent, reason: reason)) {
                    Button(RemoteCopy.reconnectNowButton) { model.openSessions.remoteTabs.reconnect(tab) }
                    if tab.sessionID != nil {
                        Button(RemoteCopy.resumeAnywayButton) { confirmation = .resumeAnyway }
                    } else if tab.agent.mintsOwnID {
                        Button(RemoteCopy.startNewPendingButton) { confirmation = .startNewPending }
                    }
                } dismiss: {
                    EmptyView()
                }
                if let lines = tab.remote?.diagnostics, !lines.isEmpty { diagnosticLines(lines) }
            }
        case .stopFailed(let message):
            notice(symbol: "exclamationmark.triangle", text: message,
                   stillRunning: message.hasSuffix(RemoteCopy.mayStillBeRunning)) {
                Button(RemoteCopy.sessionsOnMenuItem(host)) { model.showRemoteSessions(tab.host) }
            } dismiss: {
                EmptyView()
            }
        }
    }

    /// An agent on a host that ended seconds after it started: what it
    /// printed (the pane's own output, fetched with its record), then the
    /// agent's argv. The tab stays, as a local one does.
    private func exitedEarly(_ host: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.orange)
                Text(RemoteCopy.exitedImmediately(host, agent: tab.agent))
                    .font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(Array((tab.remote?.diagnostics ?? []).enumerated()), id: \.offset) { _, line in
                diagnosticLine(line)
            }
            if let argv = tab.displayArgv, !argv.isEmpty {
                Text(argv.joined(separator: " "))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .padding(.leading, 20)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surfaceFill, ignoresSafeAreaEdges: [])
        .overlay(alignment: .bottom) {
            Rectangle().fill(Palette.hairline).frame(height: 1)
        }
    }

    private func diagnosticLine(_ line: String) -> some View {
        Text(line)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 20)
    }

    /// What the pane printed before its agent ended, under a header.
    private func diagnosticLines(_ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in diagnosticLine(line) }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surfaceFill, ignoresSafeAreaEdges: [])
    }

    /// A remote band: the sentence, its answers right after it (compact
    /// Temple buttons), and dismiss-type actions alone at the trailing
    /// edge (links).
    /// `stillRunning`: the sentence says the agent may still be running
    /// there, orange as every such line is.
    private func notice<Answers: View, Dismiss: View>(symbol: String, text: String, stillRunning: Bool = false,
                                                      @ViewBuilder answers: () -> Answers,
                                                      @ViewBuilder dismiss: () -> Dismiss) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .foregroundStyle(stillRunning ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(stillRunning ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.primary))
                .textSelection(.enabled)
            HStack(spacing: 6) { answers() }
                .buttonStyle(.templeCompact)
            Spacer(minLength: 8)
            HStack(spacing: 12) { dismiss() }
                .buttonStyle(.neutralLink)
                .font(.system(size: 12))
        }
        .band()
    }

    /// The header's first line. On a host it names the host; a host that is
    /// no longer set up says only that.
    private func failureTitle(preparationError: String?, blameCommand: Bool, exited: String) -> String {
        if !tab.host.isLocal, preparationError == RemoteCopy.notSetUp(tab.host.rawValue) {
            return RemoteCopy.notSetUp(tab.host.rawValue)
        }
        if preparationError != nil {
            return tab.host.isLocal ? "\(tab.agent.displayName) failed to start."
                : RemoteCopy.failedToStart(tab.host.rawValue, agent: tab.agent)
        }
        return blameCommand ? "\(exited) — it failed to start." : "\(exited)."
    }

    /// An agent that died seconds after spawning (`OpenSessionsModel` keeps the tab
    /// precisely so its output survives). This says what Temple actually ran — the one
    /// thing the terminal can't tell you, and the only half of the story Temple is
    /// responsible for.
    ///
    /// It is careful about *whose fault* it implies. If detection has verified the
    /// binary and the CLI accepted the arguments, then the command is provably fine and
    /// the agent died for its own reasons ("no conversation found with session ID …") —
    /// so we point at the terminal, not at Settings. Blaming the command every time
    /// would send people to a screen that can't help, and train them to ignore the
    /// warning on the day the command really is at fault.
    private func launchFailure(status: Int32) -> some View {
        // A launcher's own account of why the agent never ran stands in for
        // a preparation error: the command was not at fault.
        let preparationError = tab.launchPreparationError ?? tab.launchFailure?.message
        let argv = preparationError == nil ? tab.displayArgv ?? [] : []
        // Frozen when the tab died — NOT re-derived from today's settings, which
        // would let an unrelated edit flip an old failure's verdict.
        let blameCommand = tab.commandWasSuspect
        // The status is only worth showing when it carries information. The surface
        // reports 0 for a process that plainly crashed (libghostty spawns through
        // `login`, whose own exit status is what comes back), and "(status 0)" next to
        // a failure reads as a contradiction that makes a user distrust the message.
        let exited = status == 0
            ? "\(tab.agent.displayName) exited immediately"
            : "\(tab.agent.displayName) exited immediately (status \(status))"

        return HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: "exclamationmark.octagon.fill")
                .font(.system(size: 11))
                .foregroundStyle(blameCommand ? Color.red : Color.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(failureTitle(preparationError: preparationError, blameCommand: blameCommand, exited: exited))
                    .font(.system(size: 12, weight: .medium))
                if let preparationError, preparationError != RemoteCopy.notSetUp(tab.host.rawValue) {
                    Text(preparationError)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                // The command leads only when it is what failed. Otherwise
                // the agent's own reason is in the terminal right below, and
                // a full command line with a session id was the heaviest
                // thing on screen and the least useful (design audit,
                // 2026-11); it is one click away.
                if !argv.isEmpty, blameCommand || showsFailedCommand {
                    Text(argv.joined(separator: " "))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
                // Nothing here points at the terminal: it is directly below, in view,
                // with the agent's own error in it. Say what to DO, or say nothing.
                if blameCommand && preparationError == nil {
                    Text("Check the command and arguments in Settings.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                if let message = tab.missingWorkingDirectoryMessage {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let message = tab.resumeTargetMissingMessage {
                    // States only what the engine proves (no transcript carries
                    // this id). When the row was already known transcript-less
                    // before the launch, that is the whole story; otherwise a
                    // deletion or prune leads, ahead of the /resume and /clear
                    // rotation, and nothing promises the conversation survives.
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer(minLength: 8)
            if !argv.isEmpty, !blameCommand, !showsFailedCommand {
                Button("Show Command") { showsFailedCommand = true }
                    .buttonStyle(.neutralLink)
                    .font(.system(size: 12))
            }
            if !tab.host.isLocal, preparationError == RemoteCopy.notSetUp(tab.host.rawValue) {
                // A tab on a host Temple doesn't have: Settings, at Hosts.
                Button(RemoteCopy.openSettings) { model.openSessions.openSettingsAtHosts() }
                    .buttonStyle(.templeCompact)
            } else if blameCommand && preparationError == nil {
                Button("Settings") { model.openSessions.openSettings(focusing: tab.agent) }
                    .buttonStyle(.neutralLink)
                    .font(.system(size: 12))
            } else if tab.offersArchiveForMissingTranscript {
                Button("Archive") { model.closeAndArchive(tab, undoManager: undoManager) }
                    .buttonStyle(.neutralLink)
                    .font(.system(size: 12))
            } else if tab.launchPreparationError == OpenSessionsModel.unknownDirectoryMessage, let key = tab.sessionKey {
                HStack(spacing: 12) {
                    if model.offersArchiveForUnknownDirectory(tab) {
                        Button("Archive") { model.closeAndArchive(tab, undoManager: undoManager) }
                    }
                    Button("Show in History") { model.showInHistory(key) }
                }
                .buttonStyle(.neutralLink)
                .font(.system(size: 12))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surfaceFill, ignoresSafeAreaEdges: [])
        .overlay(alignment: .bottom) {
            Rectangle().fill(Palette.hairline).frame(height: 1)
        }
    }
}

/// The two ways out of a session Temple can't reach that start another
/// agent while the original may still run.
enum RemoteConfirmation: String, Identifiable {
    case resumeAnyway, startNewPending
    var id: String { rawValue }
}

/// Resume anyway, or Start a new session: a short question, why, and the
/// command that stops the original on the host, apart and selectable.
private struct RemoteConfirmationSheet: View {
    let confirmation: RemoteConfirmation
    let host: String
    let agent: Agent
    let stopCommand: String?
    let action: () -> Void
    @Environment(\.dismiss) private var dismiss

    private var title: String {
        confirmation == .resumeAnyway ? RemoteCopy.resumeAnywayTitle : RemoteCopy.startNewPendingTitle
    }

    private var message: String {
        confirmation == .resumeAnyway ? RemoteCopy.resumeAnyway(host) : RemoteCopy.startNewPending(host, agent: agent)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 15, weight: .semibold))
            Text(message)
                .font(.system(size: 12))
                .frame(maxWidth: .infinity, alignment: .leading)
            if let stopCommand {
                VStack(alignment: .leading, spacing: 4) {
                    Text(RemoteCopy.stopHint(host))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text(stopCommand)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Palette.surfaceFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.temple)
                Button(confirmation == .resumeAnyway ? "Resume anyway" : "Start a new session") {
                    dismiss()
                    action()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.templePrimary)
            }
        }
        .padding(20)
        .frame(width: RemoteSheetMetrics.width)
    }
}

private extension View {
    /// A header band over a tab's terminal: inset, on the surface fill,
    /// with a hairline under it.
    func band() -> some View {
        padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Not up into the tab strip, which a colour fills by itself.
            .background(Palette.surfaceFill, ignoresSafeAreaEdges: [])
            .overlay(alignment: .bottom) {
                Rectangle().fill(Palette.hairline).frame(height: 1)
            }
    }
}

/// The page as a rounded panel on the window's own surface, which the sidebar
/// and the tab strip share. The active tab joins its top edge: the strip is a
/// titlebar accessory, in front of this pane, so the opaque tab covers the
/// line drawn 1 pt up into the band.
private struct PageFrame: ViewModifier {
    let tabs: Bool
    @ObservedObject var sidebar: SidebarColumn

    static let gap: CGFloat = 8
    static let radius = Radius.card

    func body(content: Content) -> some View {
        GeometryReader { pane in
            // With no tabs the band is empty, and the panel takes its room;
            // not with the sidebar away, when the window's buttons are there.
            let rise = tabs || sidebar.visibility.isSidebarHidden ? 1 : max(1, pane.safeAreaInsets.top - Self.gap)
            content
                .background(alignment: .bottom) {
                    Palette.panelBackground.padding(.top, -rise)
                }
                // Painted over the corners, not a mask: a terminal draws
                // through its own layer, and a mask would have every frame
                // of it composed again.
                .overlay {
                    ZStack {
                        Corners(radius: Self.radius).fill(Palette.tabStripBackground, style: FillStyle(eoFill: true))
                        RoundedRectangle(cornerRadius: Self.radius, style: .continuous).strokeBorder(Palette.tabStripHairline)
                    }
                    .padding(.top, -rise)
                    .allowsHitTesting(false)
                }
                // Less beside the sidebar, whose rows keep a margin already.
                .padding(.leading, !sidebar.visibility.isSidebarHidden ? 4 : Self.gap)
                .padding([.trailing, .bottom], Self.gap)
        }
        .background(Palette.tabStripBackground, ignoresSafeAreaEdges: .all)
    }

    /// What a rounded rectangle leaves of its square corners.
    private struct Corners: Shape {
        let radius: CGFloat

        func path(in rect: CGRect) -> Path {
            var path = Path(rect)
            path.addPath(RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect))
            return path
        }
    }
}
