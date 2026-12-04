import Foundation

/// Run a command Temple asks on its own, unattended and repeatedly (the
/// Gemini meter's `agy usage`), and always come back, releasing everything.
///
/// `CommandCapture` is the toolchain probes' runner and stays as it is. This
/// one differs where a poll every few minutes needs it to (ADR-047 review):
///
/// - **One thread does everything, and never blocks.** The pipe is read
///   non-blocking in the same loop that watches the process, so nothing is
///   left parked on a read. `CommandCapture` drains on a second thread that
///   can stay parked for as long as anything holds the pipe open; once per
///   poll, that is a thread and a descriptor per poll.
/// - **Process exit, not pipe close, ends the wait.** A helper the command
///   left running can hold the pipe open after the answer was written; once
///   the process has exited, output gets `exitGrace` more, then the pipe is
///   closed. Waiting for the pipe made a good answer a timeout.
/// - **Teardown waits on the process, bounded.** SIGTERM, up to a second,
///   SIGKILL, up to a second; never an unbounded `waitUntilExit`, and never a
///   wait on the reader standing in for one (a process that closed its
///   output and ignores SIGTERM hung the old teardown).
/// - **The output cap and `stop` end it at once.** `stop` is polled every
///   tick: the Gemini reader's sign-in guard sets it, and the tracked process
///   is what gets stopped, not whatever `$PPID` happens to be.
///
/// Blocks for as long as the command takes: call it from a dispatch queue,
/// not Swift's cooperative executor.
enum SupervisedCommand {
    struct Result: Equatable {
        /// stdout and stderr, interleaved as written.
        let output: String
        /// nil when the process did not exit by itself (stopped, timed out,
        /// or unkillable).
        let status: Int32?
        let timedOut: Bool
        /// `stop` answered true and the process was stopped.
        let stopped: Bool
        /// Output passed `limit` and the process was stopped.
        let truncated: Bool
    }

    static let tick: useconds_t = 20_000

    static func run(_ executable: String,
                    _ arguments: [String],
                    timeout: TimeInterval,
                    limit: Int = 64 * 1024,
                    environment: [String: String]? = nil,
                    currentDirectory: URL? = nil,
                    exitGrace: TimeInterval = 0.3,
                    stop: () -> Bool = { false }) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let reader = pipe.fileHandleForReading
        let fd = reader.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        defer { try? reader.close() }

        // Foundation closes our copy of the write end once the child has it
        // (`CommandCapture` relies on the same EOF); closing it again here
        // could close a descriptor number already reused elsewhere.
        try process.run()

        var data = Data()
        var eof = false
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        /// Reads what is there now; true once the output cap is reached.
        func drain() -> Bool {
            while !eof, data.count < limit {
                let n = read(fd, &buffer, buffer.count)
                if n > 0 { data.append(buffer, count: n) } else if n == 0 { eof = true } else { break }   // EAGAIN
            }
            if data.count > limit { data = data.prefix(limit) }
            return data.count >= limit
        }

        let deadline = Date().addingTimeInterval(timeout)
        var timedOut = false, stopped = false, truncated = false
        while process.isRunning {
            if drain() { truncated = true; break }
            if stop() { stopped = true; break }
            if Date() >= deadline { timedOut = true; break }
            usleep(tick)
        }
        if process.isRunning {
            process.terminate()
            if !waitForExit(process, seconds: 1) {
                kill(process.processIdentifier, SIGKILL)
                _ = waitForExit(process, seconds: 1)
            }
        } else {
            // Exited by itself: what it wrote is still in the pipe.
            let graceEnd = Date().addingTimeInterval(exitGrace)
            while !eof, !truncated, Date() < graceEnd {
                truncated = drain()
                if !eof { usleep(tick) }
            }
        }
        if !truncated { truncated = drain() }
        // `stop` can come true as the process exits on its own: the guard's
        // marker is what it says, whichever happened first.
        if !stopped, stop() { stopped = true }
        let exitedOnItsOwn = !process.isRunning && !timedOut && !stopped && !truncated
        return Result(output: String(decoding: data, as: UTF8.self),
                      status: exitedOnItsOwn ? process.terminationStatus : nil,
                      timedOut: timedOut, stopped: stopped, truncated: truncated)
    }

    private static func waitForExit(_ process: Process, seconds: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while process.isRunning, Date() < end { usleep(tick) }
        return !process.isRunning
    }
}
