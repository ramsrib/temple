import Foundation
import TempleCore

/// The Hosts connection manager's model (docs/designs/remote-ssh.md
/// section 7): the enabled hosts, the aliases `~/.ssh/config` offers, and
/// what each host's last Test connection found.
///
/// Settings layers (AGENTS.md): the host list is the user layer, the only
/// thing persisted, under `temple.settings.remoteHosts` in Temple's own
/// settings domain (`TempleState.settingsDefaults`, so a demo's list follows
/// `TEMPLE_DEFAULTS_SUITE`). Test results, the config's aliases and
/// anything ssh resolves are memory only and recomputed.
///
/// No flag: remote is invisible until a host is enabled. With the list
/// empty the app registers no remote host, reads no ssh config (until the
/// Hosts card is shown) and runs nothing; every remote surface (⌘N's and
/// the launcher's host rows, the shortcuts note, the sidebar's notices)
/// appears only for an enabled host (`hasHosts`). The key of the old flag
/// (`temple.feature.remoteHosts`) is ignored.
@MainActor
public final class RemoteHostsModel: ObservableObject {
    static let hostsKey = "temple.settings.remoteHosts"

    /// The enabled hosts, in the order they were added.
    @Published private(set) var records: [RemoteHostRecord]
    /// The hosts `~/.ssh/config` names, with what each sets (nil until read).
    @Published private(set) var configHosts: [SSHConfigHost]?
    /// Aliases in `~/.ssh/config` (nil until read).
    var configAliases: [String]? { configHosts?.map(\.alias) }
    /// Each host's last Test connection, by name; memory only.
    @Published private(set) var summaries: [String: HostTestSummary] = [:]
    /// When each of those tests ended.
    private(set) var testedAt: [String: Date] = [:]
    /// What Temple's own queries to each host last found, between tests
    /// (Mentes 5255d7f7); memory only.
    @Published private(set) var reachability: [String: HostReachability] = [:]

    /// The enabled list changed: the registry is rebuilt from it.
    var onChange: (() -> Void)?

    private let defaults: UserDefaults
    private let readConfigAliases: @Sendable () -> [SSHConfigHost]
    /// A read of `~/.ssh/config` is under way (off the main actor).
    @Published private(set) var configReading = false
    /// Which read is the newest: an older one that ends later is dropped.
    private var configGeneration = 0
    private let stateDirectory: () -> URL
    private let makeTest: @MainActor (RemoteHostRecord, URL) -> ConnectionTest
    /// The test in progress, per host, so Remove, Disable and Edit can stop it.
    private var running: [String: ConnectionTest] = [:]

    private let now: () -> Date

    init(defaults: UserDefaults,
         readConfigAliases: @escaping @Sendable () -> [SSHConfigHost] = { RemoteHostComposition.configHosts() },
         stateDirectory: @escaping () -> URL = { TempleState.directory },
         makeTest: @escaping @MainActor (RemoteHostRecord, URL) -> ConnectionTest = {
             RemoteHostComposition.connectionTest(for: $0, stateDirectory: $1)
         },
         now: @escaping () -> Date = { Date() }) {
        self.defaults = defaults
        self.now = now
        self.readConfigAliases = readConfigAliases
        self.stateDirectory = stateDirectory
        self.makeTest = makeTest
        records = Self.load(defaults).records
    }

    /// The hosts the registry carries: every enabled one, tested or not.
    var registeredHosts: [RemoteHostRecord] { records }

    /// At least one host is enabled: only then does any remote UI appear.
    var hasHosts: Bool { !records.isEmpty }

    func record(named name: String) -> RemoteHostRecord? { records.first { $0.name == name } }

    // MARK: ~/.ssh/config

    /// Reads the aliases (on showing the Hosts card, and as the Add host
    /// sheet opens), off the main actor: a config of thousands of hosts
    /// must not stall Settings. The newest read wins; until it ends, what
    /// the last one found stays.
    @discardableResult
    func loadConfigAliases() -> Task<Void, Never> {
        configGeneration += 1
        let generation = configGeneration
        let read = readConfigAliases
        configReading = true
        return Task { [weak self] in
            let hosts = await Task.detached(priority: .userInitiated) { read() }.value
            guard let self, generation == self.configGeneration else { return }
            self.configHosts = hosts
            self.configReading = false
        }
    }

    /// A config alias turned on or off in Temple.
    func setConfigHost(_ alias: String, enabled: Bool) {
        if enabled {
            guard record(named: alias) == nil else { return }
            mutate { $0.append(.config(alias)) }
        } else {
            remove(alias)
        }
    }

    // MARK: Hosts added in Temple

    /// Adds `record`, or replaces the one named `editing`. An edit forgets
    /// the last test: it was about the old address.
    func save(_ record: RemoteHostRecord, editing: String?) {
        if let editing {
            stopTest(editing)
            forget(editing)
            mutate { list in
                if let index = list.firstIndex(where: { $0.name == editing }) { list[index] = record }
            }
        } else {
            guard self.record(named: record.name) == nil else { return }
            mutate { $0.append(record) }
        }
    }

    /// Removes a host (or disables a config alias): its test stops, its
    /// engine and entry go. Its master, if any, is left to expire.
    func remove(_ name: String) {
        stopTest(name)
        forget(name)
        mutate { $0.removeAll { $0.name == name } }
    }

    // MARK: Tests

    /// A new Test connection for a host; its result is kept when it ends.
    func startTest(for name: String) -> ConnectionTest? {
        guard let record = record(named: name) else { return nil }
        stopTest(name)
        let test = makeTest(record, stateDirectory())
        test.onFinished = { [weak self, weak test] summary in
            guard let self, let test, self.running[name] === test else { return }
            self.recordSummary(summary, for: name)
        }
        running[name] = test
        return test
    }

    /// A finished test's findings, kept for this run only.
    func recordSummary(_ summary: HostTestSummary, for name: String) {
        guard record(named: name) != nil else { return }
        summaries[name] = summary
        testedAt[name] = now()
    }

    /// What a host's queries found. An older report that arrives late is
    /// dropped.
    func recordReachability(_ value: HostReachability, for name: String) {
        guard record(named: name) != nil else { return }
        if let known = reachability[name]?.updatedAt, let incoming = value.updatedAt, incoming < known { return }
        var value = value
        // The recorder hears only queries: a successful test since the
        // streak began ends it, so a failure after the test starts a new one.
        if let since = value.failingSince, let tested = testedAt[name], summaries[name]?.failure == nil,
           since < tested, let at = value.updatedAt, at > tested {
            value.failingSince = reachability[name]?.failingSince.flatMap { $0 > tested ? $0 : nil } ?? at
        }
        reachability[name] = value
    }

    private func forget(_ name: String) {
        summaries[name] = nil
        testedAt[name] = nil
        reachability[name] = nil
    }

    /// The sheet closed.
    func endTest(_ test: ConnectionTest) {
        test.cancel()
        if running[test.record.name] === test { running[test.record.name] = nil }
    }

    private func stopTest(_ name: String) {
        running.removeValue(forKey: name)?.cancel()
    }

    func statusLine(for name: String) -> String { status(for: name).line }

    /// A host's status: its last test, or what its sessions' queries found
    /// since, whichever is newer. A test's warning stands until the next
    /// test (a query proves the host answers, not what is installed); its
    /// failure does not, once a query got through.
    func status(for name: String, now: Date = Date()) -> HostStatus {
        HostStatus(summary: summaries[name], testedAt: testedAt[name], reach: reachability[name], now: now)
    }

    /// `.unavailable` only when a test connected and the CLI or tmux did not
    /// run; `.available` otherwise, untested and unreachable included.
    func availability(of name: String, agent: Agent) -> LaunchAvailability {
        guard let reason = summaries[name]?.unavailableReason(for: agent) else { return .available }
        return .unavailable(reason: reason)
    }

    // MARK: Persistence

    /// Read-modify-write against what is stored now, one key: an entry
    /// another Temple on the same domain added since this one loaded
    /// survives, and an entry this build cannot read is written back
    /// untouched. Not a transaction across processes (UserDefaults has
    /// none): two writes in the same instant can still lose one.
    private func mutate(_ change: (inout [RemoteHostRecord]) -> Void) {
        var list = Self.load(defaults)
        change(&list.records)
        defaults.set(list.encode(), forKey: Self.hostsKey)
        records = list.records
        onChange?()
    }

    static func load(_ defaults: UserDefaults) -> RemoteHostList {
        switch defaults.object(forKey: hostsKey) {
        case let data as Data: return RemoteHostList.decode(data)
        case let text as String: return RemoteHostList.decode(Data(text.utf8))
        default: return RemoteHostList()
        }
    }
}

/// One host's dot, its few words (the dot's tooltip, Settings' list) and
/// its status line (Mentes 5255d7f7). Each fact says where it came from
/// and when: a cold read took a bare "Connected" for a live connection,
/// and one time for both the test and the sessions' queries for the age of
/// the tool list.
struct HostStatus: Equatable {
    enum Tone: Equatable { case untested, ok, advisory, failure }

    let tone: Tone
    /// A few words with a time: "Reached 4 min ago".
    let label: String
    /// The whole status, the test's findings and the queries' on lines of
    /// their own.
    let line: String

    init(summary: HostTestSummary?, testedAt: Date?, reach: HostReachability?, now: Date) {
        let tested = testedAt ?? .distantPast
        let at = Self.clock(tested, now: now)
        // Temple's own contact, when it is newer than the test.
        var failing: (since: Date, last: Date, why: String?)?
        var reached: Date?
        if let reach, let since = reach.failingSince, (reach.updatedAt ?? since) > tested {
            failing = (since, reach.updatedAt ?? since, reach.lastFailure)
        } else if let last = reach?.lastReached, last > tested {
            reached = last
        }
        // The newest fact first: Temple's contact when it is newer than the
        // test (it is only kept when it is), the test's line after it.
        let testPart = summary.map { "Tested at \(at): \($0.statusLine)" }
            ?? "Not tested since Temple started: test the connection to check what's installed there."
        let contactPart = failing.map { Self.unreachable(since: $0.since, last: $0.last, why: $0.why, now: now) }
            ?? reached.map { Self.reached($0, now: now) }
        line = summary == nil && contactPart == nil
            ? HostTestSummary.notTested
            : [contactPart, testPart].compactMap { $0 }.joined(separator: "\n")

        if let failing {
            tone = .failure
            label = "Couldn't reach it since \(Self.clock(failing.since, now: now))"
        } else if let summary, summary.failure == nil, summary.isAdvisory {
            tone = .advisory
            label = "Tested at \(at): " + (summary.warningNames ?? "a warning")
        } else if let reached {
            tone = .ok
            label = "Temple reached it \(Self.when(reached, now: now))"
        } else if let summary {
            tone = summary.failure == nil ? .ok : .failure
            label = summary.failure == nil ? "Tested at \(at): connected" : "Tested at \(at): couldn't connect"
        } else {
            tone = .untested
            label = "Not tested since Temple started"
        }
    }

    static func reached(_ date: Date, now: Date) -> String {
        "Temple last reached it \(when(date, now: now)), while updating your tabs and sessions from this host."
    }

    static func unreachable(since: Date, last: Date, why: String?, now: Date) -> String {
        var text = "Temple's attempts to reach it have failed since \(clock(since, now: now))"
        if last > since { text += ", most recently at \(clock(last, now: now))" }
        if let why, !why.isEmpty { text += ": " + why + (why.hasSuffix(".") ? "" : ".") } else { text += "." }
        return text
    }

    /// "just now", "4 min ago", "2 hr ago", then a clock time.
    static func when(_ date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "just now"
        case ..<3_600: return "\(Int(seconds / 60)) min ago"
        case ..<(6 * 3_600): return "\(Int(seconds / 3_600)) hr ago"
        default: return "at " + clock(date, now: now)
        }
    }

    /// "11:40", or "Dec 3, 11:40" on another day.
    static func clock(_ date: Date, now: Date) -> String {
        let style: Date.FormatStyle = Calendar.current.isDate(date, inSameDayAs: now)
            ? .dateTime.hour().minute()
            : .dateTime.month(.abbreviated).day().hour().minute()
        return date.formatted(style)
    }
}
