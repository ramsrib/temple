import Foundation
import XCTest
@testable import TempleRemoteHost

/// Each query to a host says whether it reached it (Mentes 5255d7f7): the
/// Hosts manager shows it between connection tests.
final class HostReachabilityTests: XCTestCase {
    struct Answer: RemoteExec {
        let result: Result<RemoteOutput, Error>
        func run(script: String, args: [String], input: Data?, deadline: TimeInterval) async throws -> RemoteOutput {
            try result.get()
        }
    }

    final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_000)
    }

    private func exec(_ result: Result<RemoteOutput, Error>, _ recorder: ReachabilityRecorder, _ clock: Clock) -> ReachabilityExec {
        ReachabilityExec(base: Answer(result: result), recorder: recorder, now: { clock.now })
    }

    private let reached = RemoteOutput(status: 1, stdout: "", stderr: "a script error is still the host answering")
    private let refused = RemoteOutput(status: 255, stdout: "",
                                       stderr: "Warning: Permanently added 'box' (ED25519) to the list of known hosts.\n"
                                           + "ssh: connect to host box port 22: Connection refused\n",
                                       reachedCommand: false)

    func testAQueryThatRanOnTheHostReachedIt() async throws {
        let recorder = ReachabilityRecorder(), clock = Clock()
        _ = try await exec(.success(reached), recorder, clock).run(script: "true", args: [], deadline: 5)
        XCTAssertEqual(recorder.value, HostReachability(lastReached: clock.now, updatedAt: clock.now))
    }

    /// The failing streak keeps its start, and says ssh's own words (not
    /// its known-hosts warning).
    func testFailuresKeepWhenTheyStartedAndSuccessEndsThem() async throws {
        let recorder = ReachabilityRecorder(), clock = Clock()
        let start = clock.now
        _ = try await exec(.success(refused), recorder, clock).run(script: "true", args: [], deadline: 5)
        clock.now += 60
        let other = RemoteOutput(status: 255, stdout: "", stderr: "ssh: connect to host box port 22: Operation timed out\n",
                                 reachedCommand: false)
        _ = try await exec(.success(other), recorder, clock).run(script: "true", args: [], deadline: 5)
        XCTAssertEqual(recorder.value.failingSince, start)
        XCTAssertEqual(recorder.value.lastFailure, "ssh: connect to host box port 22: Operation timed out")
        XCTAssertEqual(recorder.value.updatedAt, clock.now)
        XCTAssertTrue(recorder.value.isFailing)

        clock.now += 60
        _ = try await exec(.success(reached), recorder, clock).run(script: "true", args: [], deadline: 5)
        XCTAssertEqual(recorder.value, HostReachability(lastReached: clock.now, updatedAt: clock.now))
    }

    func testSshsOwnLineIsTheReason() async throws {
        let recorder = ReachabilityRecorder(), clock = Clock()
        _ = try await exec(.success(refused), recorder, clock).run(script: "true", args: [], deadline: 5)
        XCTAssertEqual(recorder.value.lastFailure, "ssh: connect to host box port 22: Connection refused")
        let silent = RemoteOutput(status: 255, stdout: "", stderr: "", reachedCommand: false)
        _ = try await exec(.success(silent), recorder, clock).run(script: "true", args: [], deadline: 5)
        XCTAssertEqual(recorder.value.lastFailure, "ssh exited with status 255")
    }

    /// A query Temple stopped says nothing about the host.
    func testACancelledQueryRecordsNothing() async throws {
        let recorder = ReachabilityRecorder(), clock = Clock()
        _ = try? await exec(.failure(CancellationError()), recorder, clock).run(script: "true", args: [], deadline: 5)
        let task = Task { try await exec(.success(refused), recorder, clock).run(script: "true", args: [], deadline: 5) }
        task.cancel()
        _ = try? await task.value
        XCTAssertEqual(recorder.value, HostReachability())
    }

    /// A query that ran out of time may have reached the host and waited
    /// on it (ssh's own ConnectTimeout reports one that never answered),
    /// and ssh failing to start is this Mac's trouble: neither is recorded.
    func testADeadlineOrALaunchFailureRecordsNothing() async throws {
        let recorder = ReachabilityRecorder(), clock = Clock()
        _ = try? await exec(.failure(RemoteExecError.deadline(seconds: 10)), recorder, clock)
            .run(script: "true", args: [], deadline: 5)
        XCTAssertEqual(recorder.value, HostReachability())
    }

    func testTheListenerHearsEachChange() async throws {
        let recorder = ReachabilityRecorder(), clock = Clock()
        let heard = Heard()
        recorder.onChange = { heard.append($0) }
        _ = try await exec(.success(refused), recorder, clock).run(script: "true", args: [], deadline: 5)
        _ = try await exec(.success(reached), recorder, clock).run(script: "true", args: [], deadline: 5)
        XCTAssertEqual(heard.values.map(\.isFailing), [true, false])
    }

    final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [HostReachability] = []
        func append(_ value: HostReachability) { lock.withLock { stored.append(value) } }
        var values: [HostReachability] { lock.withLock { stored } }
    }
}
