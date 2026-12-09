import CryptoKit
import Foundation

// Codex subscription usage, as Codex itself reports it (ADR-059).
//
// Codex's app-server speaks JSON-RPC to other programs; `initialize`, then
// `account/rateLimits/read`, returns the account's limits fetched from OpenAI
// now (the numbers `/status` shows). Codex reads its own sign-in, wherever it
// keeps it, so Temple never touches it.
//
// Two ways to reach an app-server, cheapest first:
//   - Codex's managed background server, when one is running for the
//     session's CODEX_HOME: WebSocket text frames over its unix socket at
//     <CODEX_HOME>/app-server-control/app-server-control.sock (ccmeter's
//     route). Nothing is started.
//   - Otherwise a short-lived `codex app-server`, newline-delimited JSON over
//     stdio. It exits on end of input before answering a request in flight
//     (0.174), so stdin stays open until the answer is in, then closes and
//     Codex exits by itself.
//
// The server decides by sign-in (account_processor.rs, 2026-12-09 main):
//   ChatGPT login      limits: primary/secondary windows, planType, credits
//   signed out         error "codex account authentication required to read rate limits"
//   API key            error "chatgpt authentication required to read rate limits"
//   other provider     error with data.reason "usageUnavailable"
//   provider with a usage address: spend in individualLimit, no windows
//
// Anything else — no codex, an old one without the method, a time-out,
// offline — is a failed read, and the caller falls back to the rollout-log
// snapshot.

public enum CodexLiveUsage {
    public struct Request: Sendable {
        /// The `codex` Temple's sessions run, or nil while none is known.
        public let codexPath: String?
        /// Whether Codex's background server may be asked. A demo says no:
        /// the server under the real CODEX_HOME answers for the real account.
        public let backgroundServer: Bool
        public init(codexPath: String?, backgroundServer: Bool = true) {
            self.codexPath = codexPath
            self.backgroundServer = backgroundServer
        }
    }

    public enum Outcome: Equatable, Sendable {
        case usage(CodexUsage)
        /// The provider reports dollars spent, not plan windows.
        case spendOnly
        case signedOut
        case noPlanLimits(NoPlanLimitsReason)
        case failed(String)
    }

    static let rateLimitsID = 2
    static let appServerTimeout: TimeInterval = 15
    static let daemonTimeout: TimeInterval = 5

    /// Seams, so tests decide what each route answers.
    nonisolated(unsafe) static var environment: () -> [String: String] = { ProcessInfo.processInfo.environment }
    nonisolated(unsafe) static var viaDaemon: (_ socketPath: String) async -> Outcome? = { path in
        await offPool { readViaDaemon(socketPath: path) }
    }
    nonisolated(unsafe) static var viaAppServer: (_ codexPath: String, _ environment: [String: String]) async -> Outcome = { path, environment in
        await offPool { readViaAppServer(codexPath: path, environment: environment) }
    }

    public static func read(_ request: Request) async -> Outcome {
        guard let codexPath = request.codexPath else { return .failed("no codex to ask") }
        let environment = environment()
        let socket = daemonSocketPath(environment: environment)
        if request.backgroundServer, FileManager.default.fileExists(atPath: socket), let answer = await viaDaemon(socket) {
            if case .failed(let reason) = answer {
                UsageLog.info("codex usage: the background server did not answer (\(reason)); starting codex app-server")
            } else {
                return answer
            }
        }
        return await viaAppServer(codexPath, environment)
    }

    /// Codex keeps everything under CODEX_HOME, ~/.codex by default; its
    /// background server's socket is there too.
    static func daemonSocketPath(environment: [String: String]) -> String {
        let home = environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
        return (home as NSString).appendingPathComponent("app-server-control/app-server-control.sock")
    }

    private static func offPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async { done.resume(returning: work()) }
        }
    }

    static func requestLine(_ object: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes, .sortedKeys])) ?? Data()
        data.append(UInt8(ascii: "\n"))
        return data
    }

    static let initialize: [String: Any] = ["id": 1, "method": "initialize",
                                            "params": ["clientInfo": ["name": "temple", "version": "1"]]]
    static let initialized: [String: Any] = ["method": "initialized"]
    static let rateLimitsRead: [String: Any] = ["id": rateLimitsID, "method": "account/rateLimits/read", "params": NSNull()]

    // MARK: Answers

    /// The JSON-RPC message answering the rate-limits request, if `line` is it.
    static func rateLimitsAnswer(_ line: Substring) -> [String: Any]? {
        guard line.hasPrefix("{"),
              let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              (object["id"] as? Int) == rateLimitsID else { return nil }
        return object
    }

    /// What `account/rateLimits/read`'s answer says. Pure.
    public static func parse(answer: [String: Any]) -> Outcome {
        if let error = answer["error"] as? [String: Any] {
            let message = (error["message"] as? String) ?? ""
            let reason = (error["data"] as? [String: Any])?["reason"] as? String
            if reason == "usageUnavailable" { return .noPlanLimits(.otherProvider(nil)) }
            // Codex's own two messages (account_processor.rs), exactly: a
            // backend error that happens to mention authentication is a
            // transient failure, not a sign-in fact that sticks.
            let lower = message.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if lower == "chatgpt authentication required to read rate limits" { return .noPlanLimits(.apiKey) }
            if lower == "codex account authentication required to read rate limits" { return .signedOut }
            // Its words are not logged (they may name the account): the code.
            let code = (error["code"] as? NSNumber).map { " (code \($0))" } ?? ""
            return .failed("codex answered an error\(code)")
        }
        guard let result = answer["result"] as? [String: Any],
              let limits = result["rateLimits"] as? [String: Any] else {
            return .failed("codex answered without rate limits")
        }
        // Bucket by each window's own length, never by slot: OpenAI has moved
        // the weekly window into `primary` before (see the snapshot reader).
        // Only the lengths the card has words for: a monthly or a two-hour
        // window is not shown as "Weekly" or "5-hour".
        var fiveHour: UsageWindow?, weekly: UsageWindow?, unknownLength = false
        for slot in ["primary", "secondary"] {
            guard let window = limits[slot] as? [String: Any] else { continue }
            guard let used = window["usedPercent"] as? NSNumber, CFGetTypeID(used) != CFBooleanGetTypeID(),
                  let minutes = window["windowDurationMins"] as? NSNumber else { unknownLength = true; continue }
            switch CodexWindowLength(minutes: minutes.doubleValue) {
            case .fiveHour?: fiveHour = UsageWindow(pct: used.doubleValue)
            case .weekly?: weekly = UsageWindow(pct: used.doubleValue)
            case nil: unknownLength = true
            }
        }
        if fiveHour == nil, weekly == nil {
            if unknownLength { return .failed("codex reported windows of lengths Temple does not show") }
            return limits["individualLimit"] is [String: Any] ? .spendOnly : .failed("codex reported no windows")
        }
        return .usage(CodexUsage(plan: limits["planType"] as? String, capturedAt: nil,
                                 fiveHour: fiveHour, weekly: weekly, live: true))
    }

    // MARK: A short-lived app-server

    static func readViaAppServer(codexPath: String, environment: [String: String]) -> Outcome {
        var input = requestLine(initialize)
        input.append(requestLine(initialized))
        input.append(requestLine(rateLimitsRead))
        let result: SupervisedCommand.Result
        do {
            result = try SupervisedCommand.run(codexPath, ["app-server"], timeout: appServerTimeout, limit: 1024 * 1024,
                                               environment: environment,
                                               currentDirectory: FileManager.default.temporaryDirectory,
                                               input: input,
                                               answered: { output in
                                                   guard let end = output.lastIndex(of: UInt8(ascii: "\n")) else { return false }
                                                   return String(decoding: output[..<end], as: UTF8.self)
                                                       .split(whereSeparator: \.isNewline)
                                                       .contains { rateLimitsAnswer($0) != nil }
                                               })
        } catch {
            return .failed("codex could not be started: \(error.localizedDescription)")
        }
        if result.truncated { return .failed("codex wrote more than expected") }
        let answer = result.output.split(whereSeparator: \.isNewline).lazy.compactMap { rateLimitsAnswer($0) }.first
        guard let answer else {
            return .failed(result.timedOut ? "codex did not answer within \(Int(appServerTimeout))s" : "codex app-server gave no answer")
        }
        return parse(answer: answer)
    }

    // MARK: The background server's socket

    /// nil when there is no server to talk to (no socket, refused, not a
    /// WebSocket): the caller starts its own. Blocks up to `daemonTimeout`.
    static func readViaDaemon(socketPath: String) -> Outcome? {
        guard let client = DaemonSocket(path: socketPath, timeout: daemonTimeout) else { return nil }
        defer { client.close() }
        guard client.upgrade() else { return nil }
        guard client.send(initialize) else { return .failed("could not write to the background server") }
        var initializedSent = false
        while let message = client.nextMessage() {
            switch message["id"] as? Int {
            case 1:
                guard message["result"] != nil else { return .failed("the background server refused initialize") }
                guard client.send(initialized), client.send(rateLimitsRead) else {
                    return .failed("could not write to the background server")
                }
                initializedSent = true
            case rateLimitsID where initializedSent:
                return parse(answer: message)
            default:
                continue   // a notification
            }
        }
        return .failed(client.timedOut ? "the background server did not answer within \(Int(daemonTimeout))s"
                                       : "the background server closed the connection")
    }
}

/// A minimal WebSocket client over a unix socket, enough for a few JSON-RPC
/// messages (ccmeter's, ported): masked text frames out; unmasked,
/// unfragmented text frames in. Anything else ends the exchange.
final class DaemonSocket {
    private let fd: Int32
    private let deadline: TimeInterval
    private var buffer = Data()
    private(set) var timedOut = false

    init?(path: String, timeout: TimeInterval) {
        // sun_path holds 104 bytes; a long home folder's socket path goes
        // through the link's target, which is short (/private/tmp/...).
        var target = path
        if target.utf8.count >= 104, let resolved = realpath(path, nil) {
            target = String(cString: resolved)
            free(resolved)
        }
        guard target.utf8.count < 104 else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // Every read and write is bounded; the overall deadline is checked
        // between them.
        var slice = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &slice, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &slice, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            let bytes = Array(target.utf8)
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { Darwin.close(fd); return nil }
        // Codex's own checks: the socket and whoever answers on it are this
        // user, so a listener someone else put there is never asked.
        // And it lives in the private folder Codex makes for it (its own
        // user, mode 0700), which a forwarded socket placed beside it does not.
        var peerUID: uid_t = 0, peerGID: gid_t = 0
        var status = stat(), folder = stat()
        let resolved = realpath(target, nil).map { path -> String in defer { free(path) }; return String(cString: path) } ?? target
        guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == geteuid(),
              stat(resolved, &status) == 0, status.st_uid == geteuid(),
              stat((resolved as NSString).deletingLastPathComponent, &folder) == 0,
              folder.st_uid == geteuid(), folder.st_mode & 0o777 == 0o700
        else { Darwin.close(fd); return nil }
        self.fd = fd
        self.deadline = ProcessInfo.processInfo.systemUptime + timeout
    }

    func close() { Darwin.close(fd) }

    private var expired: Bool {
        if ProcessInfo.processInfo.systemUptime >= deadline { timedOut = true }
        return timedOut
    }

    private func write(_ data: Data) -> Bool {
        var sent = 0
        while sent < data.count {
            if expired { return false }
            let n = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: sent), data.count - sent) }
            if n > 0 { sent += n } else if n < 0, errno == EAGAIN || errno == EINTR { continue } else { return false }
        }
        return true
    }

    /// Reads what is there into the buffer; false on end of stream or error.
    private func fill() -> Bool {
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while !expired {
            let n = read(fd, &chunk, chunk.count)
            if n > 0 { buffer.append(chunk, count: n); return true }
            if n == 0 { return false }
            if errno == EAGAIN || errno == EINTR { continue }
            return false
        }
        return false
    }

    /// The HTTP/1.1 upgrade on GET /, checked as RFC 6455 says: a 101 whose
    /// Sec-WebSocket-Accept answers this request's key.
    func upgrade() -> Bool {
        var key = [UInt8](repeating: 0, count: 16)
        arc4random_buf(&key, key.count)
        let encodedKey = Data(key).base64EncodedString()
        let request = "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Key: \(encodedKey)\r\nSec-WebSocket-Version: 13\r\n\r\n"
        guard write(Data(request.utf8)) else { return false }
        let end = Data("\r\n\r\n".utf8)
        while buffer.range(of: end) == nil {
            guard buffer.count < 16 * 1024, fill() else { return false }
        }
        let range = buffer.range(of: end)!
        let head = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
        buffer = Data(buffer[range.upperBound...])
        return Self.acceptsUpgrade(head: head, key: encodedKey)
    }

    static func acceptsUpgrade(head: String, key: String) -> Bool {
        let lines = head.components(separatedBy: "\r\n")
        guard let status = lines.first, status.hasPrefix("HTTP/1.1 101 ") || status == "HTTP/1.1 101" else { return false }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            headers[parts[0].trimmingCharacters(in: .whitespaces).lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
        }
        let expected = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        let connection = (headers["connection"] ?? "").lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return headers["upgrade"]?.lowercased() == "websocket" && connection.contains("upgrade")
            && headers["sec-websocket-accept"] == expected
    }

    func send(_ object: [String: Any]) -> Bool {
        guard let payload = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes, .sortedKeys]) else { return false }
        return write(Self.frame(payload))
    }

    /// A masked, final text frame, as a client must send.
    static func frame(_ payload: Data) -> Data {
        var frame = Data([0x81])
        let count = payload.count
        if count < 126 {
            frame.append(0x80 | UInt8(count))
        } else if count < 65_536 {
            frame.append(0x80 | 126)
            frame.append(contentsOf: [UInt8(count >> 8), UInt8(count & 0xff)])
        } else {
            frame.append(0x80 | 127)
            frame.append(contentsOf: (0..<8).reversed().map { UInt8((UInt64(count) >> (UInt64($0) * 8)) & 0xff) })
        }
        var mask = [UInt8](repeating: 0, count: 4)
        arc4random_buf(&mask, 4)
        frame.append(contentsOf: mask)
        frame.append(contentsOf: payload.enumerated().map { $0.element ^ mask[$0.offset % 4] })
        return frame
    }

    /// The next JSON object in a text frame, or nil once the exchange can't
    /// go on (closed, timed out, a frame this client does not take).
    func nextMessage() -> [String: Any]? {
        while true {
            switch DaemonSocket.takeFrame(&buffer) {
            case .needMore:
                guard fill() else { return nil }
            case .unusable:
                return nil
            case .skip:
                continue
            case .text(let payload):
                if let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] { return object }
            }
        }
    }

    enum Frame: Equatable {
        case needMore, unusable, skip
        case text(Data)
    }

    /// Takes one server frame off the front of `buffer`. Pure.
    static func takeFrame(_ buffer: inout Data) -> Frame {
        let bytes = [UInt8](buffer.prefix(10))
        guard bytes.count >= 2 else { return .needMore }
        let fin = bytes[0] & 0x80 != 0, opcode = bytes[0] & 0x0f
        if bytes[1] & 0x80 != 0 { return .unusable }   // a server never masks
        var length = Int(bytes[1] & 0x7f), offset = 2
        if length == 126 {
            guard bytes.count >= 4 else { return .needMore }
            length = Int(bytes[2]) << 8 | Int(bytes[3]); offset = 4
        } else if length == 127 {
            guard bytes.count >= 10 else { return .needMore }
            var value: UInt64 = 0
            for byte in bytes[2..<10] { value = value << 8 | UInt64(byte) }
            guard value < 16 * 1024 * 1024 else { return .unusable }
            length = Int(value); offset = 10
        }
        guard buffer.count >= offset + length else { return .needMore }
        let start = buffer.startIndex
        let payload = Data(buffer[(start + offset)..<(start + offset + length)])
        buffer = Data(buffer[(start + offset + length)...])
        switch opcode {
        case 0x8: return .unusable                     // close
        case 0x1: return fin ? .text(payload) : .unusable   // fragmented: start one instead
        default: return .skip                          // ping, pong, binary
        }
    }
}
