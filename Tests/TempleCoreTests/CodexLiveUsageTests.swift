import CryptoKit
import XCTest
@testable import TempleCore

/// Codex usage from Codex itself (ADR-059), and the names its plans go by.
final class CodexLiveUsageTests: XCTestCase {
    // MARK: Plan names

    func testPlanNamesAreCodexsOwn() {
        let expected: [String: String] = [
            "free": "Free", "plus": "Plus", "pro": "Pro 200", "prolite": "Pro 100", "promax": "Pro 500",
            "team": "Business", "self_serve_business_usage_based": "Business",
            "self_serve_business_prolite": "Business Premium", "business": "Enterprise",
            "enterprise_cbp_automation": "Enterprise (Automation)", "edu_plus": "Edu Plus",
            "sci": "Academic Researchers", "PLUS": "Plus",
        ]
        for (id, name) in expected { XCTAssertEqual(CodexPlanName.label(for: id), name, id) }
    }

    func testAnUnlistedPlanStillReadsAsWords() {
        XCTAssertEqual(CodexPlanName.label(for: "self_serve_business_pro"), "Business Pro")
        XCTAssertEqual(CodexPlanName.label(for: "galaxy_max"), "Galaxy Max")
        XCTAssertNil(CodexPlanName.label(for: "unknown"))
        XCTAssertNil(CodexPlanName.label(for: ""))
        XCTAssertNil(CodexPlanName.label(for: nil))
    }

    // MARK: Answers, in the shape codex 0.174 gives (2026-12-09)

    private func answer(_ limits: [String: Any]) -> [String: Any] {
        ["id": CodexLiveUsage.rateLimitsID,
         "result": ["accountId": "acct", "ordinaryUsageAllowed": true, "rateLimits": limits,
                    "rateLimitsByLimitId": ["codex": limits]]]
    }

    func testWindowsAreBucketedByLengthNotSlot() {
        let limits: [String: Any] = [
            "limitId": "codex", "planType": "self_serve_business_prolite",
            "primary": ["usedPercent": 64, "windowDurationMins": 10_080, "resetsAt": 1_781_000_000],
            "secondary": ["usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1_780_100_000],
            "credits": ["hasCredits": false, "unlimited": false],
        ]
        guard case .usage(let reading) = CodexLiveUsage.parse(answer: answer(limits)) else { return XCTFail("expected usage") }
        XCTAssertEqual(reading.weekly?.pct, 64)
        XCTAssertEqual(reading.fiveHour?.pct, 12)
        XCTAssertEqual(reading.plan, "self_serve_business_prolite")
        XCTAssertTrue(reading.live)
        XCTAssertNil(reading.capturedAt)
    }

    func testWhatEachSignInAnswers() {
        func error(_ message: String, reason: String? = nil) -> [String: Any] {
            var error: [String: Any] = ["code": -32600, "message": message]
            if let reason { error["data"] = ["reason": reason] }
            return ["id": CodexLiveUsage.rateLimitsID, "error": error]
        }
        XCTAssertEqual(CodexLiveUsage.parse(answer: error("codex account authentication required to read rate limits")), .signedOut)
        XCTAssertEqual(CodexLiveUsage.parse(answer: error("chatgpt authentication required to read rate limits")), .noPlanLimits(.apiKey))
        XCTAssertEqual(CodexLiveUsage.parse(answer: error("usage is not available", reason: "usageUnavailable")), .noPlanLimits(.otherProvider(nil)))
        guard case .failed = CodexLiveUsage.parse(answer: error("internal error: upstream authentication required, retry")) else {
            return XCTFail("only Codex's own sign-in messages are a sign-in fact")
        }
        guard case .failed = CodexLiveUsage.parse(answer: error("failed to fetch codex rate limits: timeout")) else {
            return XCTFail("a failed fetch is a failure, so the snapshot shows")
        }
        let spend: [String: Any] = ["individualLimit": ["unit": "usd", "limit": "100", "used": "12.5",
                                                         "remainingPercent": 87, "resetsAt": 1_781_000_000]]
        XCTAssertEqual(CodexLiveUsage.parse(answer: answer(spend)), .spendOnly)
        guard case .failed = CodexLiveUsage.parse(answer: answer([:])) else { return XCTFail("no windows, no spend") }
    }

    func testOnlyWindowLengthsTheCardNamesAreShown() {
        let monthly: [String: Any] = ["primary": ["usedPercent": 40, "windowDurationMins": 43_200]]
        guard case .failed = CodexLiveUsage.parse(answer: answer(monthly)) else { return XCTFail("a month is not a week") }
        let mixed: [String: Any] = ["primary": ["usedPercent": 40, "windowDurationMins": 43_200],
                                    "secondary": ["usedPercent": 5, "windowDurationMins": 300]]
        guard case .usage(let reading) = CodexLiveUsage.parse(answer: answer(mixed)) else { return XCTFail("expected usage") }
        XCTAssertEqual(reading.fiveHour?.pct, 5)
        XCTAssertNil(reading.weekly)
        let flag: [String: Any] = ["primary": ["usedPercent": true, "windowDurationMins": 300]]
        guard case .failed = CodexLiveUsage.parse(answer: answer(flag)) else { return XCTFail("a boolean is not a percentage") }
    }

    func testASocketOutsideAPrivateFolderIsNotAsked() throws {
        let folder = "/tmp/temple-ws-\(UUID().uuidString.prefix(8))"
        XCTAssertEqual(mkdir(folder, 0o755), 0)
        let path = folder + "/s.sock"
        defer { unlink(path); rmdir(folder) }
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { Darwin.close(listener) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            let bytes = Array(path.utf8); raw.copyBytes(from: bytes); raw[bytes.count] = 0
        }
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(listen(listener, 1), 0)
        XCTAssertNil(DaemonSocket(path: path, timeout: 1), "a folder others can write to is not Codex's")
    }

    func testTheSnapshotShowsOnlyTheWindowsTheCardNames() {
        let text = #"{"payload":{"rate_limits":{"primary":{"used_percent":40,"window_minutes":43200},"secondary":{"used_percent":5,"window_minutes":120}}}}"#
        XCTAssertNil(CodexUsageReader.latestSnapshot(inFileText: text, capturedAt: nil))
    }

    func testErrorWordsStayOutOfTheLog() {
        let secret = "token sk-SENTINEL for someone@example.com"
        guard case .failed(let reason) = CodexLiveUsage.parse(answer: ["id": 2, "error": ["code": -32603, "message": secret]]) else {
            return XCTFail("expected failed")
        }
        XCTAssertFalse(reason.contains("SENTINEL") || reason.contains("example.com"))
    }

    func testTheUpgradeMustAnswerTheKey() {
        // RFC 6455's own example.
        let key = "dGhlIHNhbXBsZSBub25jZQ=="
        XCTAssertTrue(DaemonSocket.acceptsUpgrade(
            head: "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", key: key))
        XCTAssertFalse(DaemonSocket.acceptsUpgrade(head: "HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: x", key: key))
        XCTAssertFalse(DaemonSocket.acceptsUpgrade(
            head: "HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", key: key),
            "no Upgrade header")
        XCTAssertTrue(DaemonSocket.acceptsUpgrade(
            head: "HTTP/1.1 101 Switching Protocols\r\nupgrade: WebSocket\r\nconnection: keep-alive, Upgrade\r\nsec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", key: key))
        XCTAssertFalse(DaemonSocket.acceptsUpgrade(head: "HTTP/1.1 200 OK\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", key: key))
    }

    func testABackgroundServerIsAskedOnlyWhenAllowed() async {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-home-\(UUID().uuidString)")
        let control = home.appendingPathComponent("app-server-control")
        try? FileManager.default.createDirectory(at: control, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: control.appendingPathComponent("app-server-control.sock").path, contents: nil)
        defer { try? FileManager.default.removeItem(at: home) }
        let saved = (CodexLiveUsage.environment, CodexLiveUsage.viaDaemon, CodexLiveUsage.viaAppServer)
        defer { (CodexLiveUsage.environment, CodexLiveUsage.viaDaemon, CodexLiveUsage.viaAppServer) = saved }
        nonisolated(unsafe) var routes: [String] = []
        CodexLiveUsage.environment = { ["CODEX_HOME": home.path] }
        CodexLiveUsage.viaDaemon = { _ in routes.append("daemon"); return .signedOut }
        CodexLiveUsage.viaAppServer = { _, _ in routes.append("app-server"); return .signedOut }

        _ = await CodexLiveUsage.read(.init(codexPath: "/x/codex"))
        XCTAssertEqual(routes, ["daemon"])
        routes = []
        _ = await CodexLiveUsage.read(.init(codexPath: "/x/codex", backgroundServer: false))
        XCTAssertEqual(routes, ["app-server"], "a demo never reaches the real account's server")
        routes = []
        CodexLiveUsage.viaDaemon = { _ in routes.append("daemon"); return .failed("closed") }
        _ = await CodexLiveUsage.read(.init(codexPath: "/x/codex"))
        XCTAssertEqual(routes, ["daemon", "app-server"], "a server that fails is passed over")
        routes = []
        _ = await CodexLiveUsage.read(.init(codexPath: nil))
        XCTAssertEqual(routes, [], "no codex known: nothing is asked")
    }

    func testTheSocketLivesUnderCodexHome() {
        XCTAssertEqual(CodexLiveUsage.daemonSocketPath(environment: ["CODEX_HOME": "/x/codex"]),
                       "/x/codex/app-server-control/app-server-control.sock")
        XCTAssertTrue(CodexLiveUsage.daemonSocketPath(environment: [:])
            .hasSuffix("/.codex/app-server-control/app-server-control.sock"))
    }

    // MARK: A short-lived app-server

    /// A stand-in that exits on end of input before answering, as codex does:
    /// the answer only comes because stdin stays open until it is in.
    func testTheAppServerConversation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("codex-standin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("codex")
        try """
        #!/bin/sh
        [ "$1" = app-server ] || exit 2
        while read -r line; do
          case "$line" in
            *'"method":"initialize"'*) echo '{"id":1,"result":{"userAgent":"standin"}}' ;;
            *'"method":"account/rateLimits/read"'*)
              sleep 0.3
              echo '{"method":"account/updated","params":{}}'
              echo '{"id":2,"result":{"rateLimits":{"planType":"plus","primary":{"usedPercent":7,"windowDurationMins":300},"secondary":{"usedPercent":30,"windowDurationMins":10080}}}}' ;;
          esac
        done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let started = Date()
        let outcome = CodexLiveUsage.readViaAppServer(codexPath: script.path, environment: ["PATH": "/usr/bin:/bin"])
        guard case .usage(let reading) = outcome else { return XCTFail("expected usage, got \(outcome)") }
        XCTAssertEqual(reading.fiveHour?.pct, 7)
        XCTAssertEqual(reading.weekly?.pct, 30)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testRequestsGoInOrder() {
        let lines = [CodexLiveUsage.initialize, CodexLiveUsage.initialized, CodexLiveUsage.rateLimitsRead]
            .map { String(decoding: CodexLiveUsage.requestLine($0), as: UTF8.self) }
        XCTAssertTrue(lines.allSatisfy { $0.hasSuffix("\n") && !$0.dropLast().contains("\n") })
        XCTAssertTrue(lines[2].contains(#""method":"account/rateLimits/read""#))
    }

    // MARK: The background server's frames

    func testServerFramesAreTakenOneAtATime() {
        func frame(_ opcode: UInt8, _ payload: String, fin: Bool = true) -> Data {
            let bytes = Array(payload.utf8)
            var data = Data([(fin ? 0x80 : 0) | opcode])
            if bytes.count < 126 { data.append(UInt8(bytes.count)) } else {
                data.append(126); data.append(contentsOf: [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xff)])
            }
            data.append(contentsOf: bytes)
            return data
        }
        let long = String(repeating: "x", count: 300)
        var buffer = frame(0x9, "") + frame(0x1, #"{"id":1}"#) + frame(0x1, long)
        XCTAssertEqual(DaemonSocket.takeFrame(&buffer), .skip, "a ping")
        XCTAssertEqual(DaemonSocket.takeFrame(&buffer), .text(Data(#"{"id":1}"#.utf8)))
        XCTAssertEqual(DaemonSocket.takeFrame(&buffer), .text(Data(long.utf8)))
        XCTAssertEqual(DaemonSocket.takeFrame(&buffer), .needMore)

        var partial = frame(0x1, long).prefix(100)
        XCTAssertEqual(DaemonSocket.takeFrame(&partial), .needMore)
        var closing = frame(0x8, "")
        XCTAssertEqual(DaemonSocket.takeFrame(&closing), .unusable)
        var fragment = frame(0x1, "{", fin: false)
        XCTAssertEqual(DaemonSocket.takeFrame(&fragment), .unusable)
    }

    func testNoSocketMeansNoClient() {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("nosuch-\(UUID().uuidString).sock").path
        XCTAssertNil(CodexLiveUsage.readViaDaemon(socketPath: path), "nil: the caller starts its own app-server")
    }

    /// The whole exchange with a stand-in for Codex's background server:
    /// upgrade, masked requests in order, a notification passed over, the answer.
    func testTheBackgroundServerConversation() throws {
        // A private folder, as Codex makes for its socket (0700, this user).
        let folder = "/tmp/temple-ws-\(UUID().uuidString.prefix(8))"
        XCTAssertEqual(mkdir(folder, 0o700), 0)
        let path = folder + "/s.sock"
        defer { unlink(path); rmdir(folder) }
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            let bytes = Array(path.utf8); raw.copyBytes(from: bytes); raw[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(listener, 1), 0)

        let methods = LockedList()
        let server = Thread {
            let fd = accept(listener, nil, nil)
            defer { Darwin.close(fd); Darwin.close(listener) }
            var buffer = Data()
            func fill() -> Bool {
                var chunk = [UInt8](repeating: 0, count: 4096)
                let n = read(fd, &chunk, chunk.count)
                if n > 0 { buffer.append(chunk, count: n) }
                return n > 0
            }
            func send(_ text: String) {
                let bytes = Array(text.utf8)
                var frame = Data([0x81])
                if bytes.count < 126 { frame.append(UInt8(bytes.count)) } else {
                    frame.append(126); frame.append(contentsOf: [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xff)])
                }
                frame.append(contentsOf: bytes)
                _ = frame.withUnsafeBytes { write(fd, $0.baseAddress!, frame.count) }
            }
            /// One masked client frame, unmasked.
            func nextRequest() -> [String: Any]? {
                while true {
                    let b = [UInt8](buffer)
                    if b.count >= 2 {
                        guard b[1] & 0x80 != 0 else { return nil }   // a client must mask
                        var length = Int(b[1] & 0x7f), offset = 2
                        if length == 126, b.count >= 4 { length = Int(b[2]) << 8 | Int(b[3]); offset = 4 }
                        if b.count >= offset + 4 + length {
                            let mask = Array(b[offset..<(offset + 4)])
                            let payload = Data(b[(offset + 4)..<(offset + 4 + length)].enumerated().map { $0.element ^ mask[$0.offset % 4] })
                            buffer = Data(b[(offset + 4 + length)...])
                            return try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
                        }
                    }
                    guard fill() else { return nil }
                }
            }
            while buffer.range(of: Data("\r\n\r\n".utf8)) == nil { guard fill() else { return } }
            let end = buffer.range(of: Data("\r\n\r\n".utf8))!
            let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
            buffer = Data(buffer[end.upperBound...])
            let key = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("sec-websocket-key:") }
                .map { String($0.dropFirst("sec-websocket-key:".count)).trimmingCharacters(in: .whitespaces) } ?? ""
            let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
            let reply = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
            _ = reply.withCString { write(fd, $0, strlen($0)) }
            while let request = nextRequest() {
                let method = request["method"] as? String ?? ""
                methods.append(method)
                switch method {
                case "initialize": send(#"{"id":1,"result":{"userAgent":"standin"}}"#)
                case "account/rateLimits/read":
                    send(#"{"method":"account/rateLimits/updated","params":{}}"#)
                    send(#"{"id":2,"result":{"rateLimits":{"planType":"pro","primary":{"usedPercent":3,"windowDurationMins":300}}}}"#)
                    return
                default: continue
                }
            }
        }
        server.start()

        let outcome = CodexLiveUsage.readViaDaemon(socketPath: path)
        guard case .usage(let reading)? = outcome else { return XCTFail("expected usage, got \(String(describing: outcome))") }
        XCTAssertEqual(reading.fiveHour?.pct, 3)
        XCTAssertEqual(reading.plan, "pro")
        XCTAssertEqual(methods.items, ["initialize", "initialized", "account/rateLimits/read"])
    }
}

private final class LockedList: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func append(_ item: String) { lock.lock(); list.append(item); lock.unlock() }
    var items: [String] { lock.lock(); defer { lock.unlock() }; return list }
}
