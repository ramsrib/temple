import Foundation

/// What Temple's own queries to a host last found, between connection
/// tests: when one last reached it, and since when they have failed
/// (Mentes 5255d7f7). Memory only. The Hosts manager shows it beside the
/// last test, whichever is newer.
public struct HostReachability: Sendable, Equatable {
    /// The last query that ran on the host.
    public var lastReached: Date?
    /// The first failure since the last success; nil while queries reach it.
    public var failingSince: Date?
    /// The last failure, in ssh's words (its first line).
    public var lastFailure: String?
    /// When the newest of these happened.
    public var updatedAt: Date?

    public init(lastReached: Date? = nil, failingSince: Date? = nil, lastFailure: String? = nil,
                updatedAt: Date? = nil) {
        self.lastReached = lastReached; self.failingSince = failingSince
        self.lastFailure = lastFailure; self.updatedAt = updatedAt
    }

    public var isFailing: Bool { failingSince != nil }
}

/// Records each query's outcome; thread-safe, so an exec on any task can
/// report. `onChange` hears every change (on the recording task).
public final class ReachabilityRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var current = HostReachability()
    private var listener: (@Sendable (HostReachability) -> Void)?

    public init() {}

    public var value: HostReachability { lock.withLock { current } }

    public var onChange: (@Sendable (HostReachability) -> Void)? {
        get { lock.withLock { listener } }
        set { lock.withLock { listener = newValue } }
    }

    func reached(at date: Date) {
        update {
            $0.lastReached = date; $0.failingSince = nil; $0.lastFailure = nil; $0.updatedAt = date
        }
    }

    func failed(at date: Date, why: String) {
        update {
            if $0.failingSince == nil { $0.failingSince = date }
            $0.lastFailure = why; $0.updatedAt = date
        }
    }

    private func update(_ change: (inout HostReachability) -> Void) {
        let (value, listener) = lock.withLock { () -> (HostReachability, (@Sendable (HostReachability) -> Void)?) in
            change(&current)
            return (current, self.listener)
        }
        listener?(value)
    }
}

/// An exec that tells a recorder whether each query reached the host: its
/// marker arrived (`reachedCommand`), or ssh, the master or the network
/// failed first. A cancelled or timed-out query says nothing about it.
struct ReachabilityExec: RemoteExec {
    let base: RemoteExec
    let recorder: ReachabilityRecorder
    let now: @Sendable () -> Date

    func run(script: String, args: [String], input: Data?, deadline: TimeInterval) async throws -> RemoteOutput {
        do {
            let output = try await base.run(script: script, args: args, input: input, deadline: deadline)
            if Task.isCancelled { return output }
            if output.reachedCommand {
                recorder.reached(at: now())
            } else {
                recorder.failed(at: now(), why: Self.firstLine(output.stderr) ?? "ssh exited with status \(output.status)")
            }
            return output
        } catch {
            // A cancelled query says nothing about the host, nor does a
            // deadline (the query may have reached it and then waited on its
            // disk; ssh's own ConnectTimeout reports a host that never
            // answered) or ssh failing to start here.
            if !Task.isCancelled, !(error is CancellationError), !(error is RemoteExecError) {
                recorder.failed(at: now(), why: Self.firstLine(error.localizedDescription) ?? "the query failed")
            }
            throw error
        }
    }

    static func firstLine(_ text: String) -> String? {
        text.split(whereSeparator: \.isNewline).lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("Warning: Permanently added") }
    }
}
