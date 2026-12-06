import CryptoKit
import Foundation
import Network
import Testing
@testable import HermesKit

@Suite(.timeLimit(.minutes(1)))
struct ProviderSetupTests {
    /// A small double-protocol gateway: HTTP for the provider routes, websocket for JSON-RPC.
    private final class SetupServer: @unchecked Sendable {
        typealias RPCResponder = @Sendable (_ method: String, _ params: [String: Any]) -> [String: Any]
        typealias HTTPResponder = @Sendable (_ method: String, _ path: String, _ query: [String: String], _ body: [String: Any]) -> (Int, [String: Any])

        private let listener: NWListener
        private let queue = DispatchQueue(label: "ProviderSetupTests.SetupServer")
        private let rpc: RPCResponder
        private let http: HTTPResponder
        private var rpcLog: [(method: String, params: [String: Any])] = []
        private var httpLog: [(method: String, path: String, query: [String: String], body: [String: Any])] = []

        private init(listener: NWListener, rpc: @escaping RPCResponder, http: @escaping HTTPResponder) {
            self.listener = listener
            self.rpc = rpc
            self.http = http
        }

        static func start(
            rpc: @escaping RPCResponder,
            http: @escaping HTTPResponder
        ) async throws -> (SetupServer, GatewayEndpoint) {
            let listener = try NWListener(using: .tcp, on: .any)
            let server = SetupServer(listener: listener, rpc: rpc, http: http)
            let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        listener.stateUpdateHandler = nil
                        continuation.resume(returning: listener.port!.rawValue)
                    case .failed(let error):
                        listener.stateUpdateHandler = nil
                        continuation.resume(throwing: error)
                    default: break
                    }
                }
                listener.newConnectionHandler = { connection in server.take(connection) }
                listener.start(queue: server.queue)
            }
            return (server, GatewayEndpoint("127.0.0.1:\(port)")!)
        }

        func stop() { listener.cancel() }

        func rpcParams(of method: String) -> [[String: Any]] {
            queue.sync { rpcLog.filter { $0.method == method }.map(\.params) }
        }

        func httpRequests(to path: String) -> [(method: String, query: [String: String], body: [String: Any])] {
            queue.sync { httpLog.filter { $0.path == path }.map { ($0.method, $0.query, $0.body) } }
        }

        private func take(_ connection: NWConnection) {
            let state = ConnectionState()
            connection.start(queue: queue)
            receive(connection, state: state)
        }

        private func receive(_ connection: NWConnection, state: ConnectionState) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self else { connection.cancel(); return }
                if let data { state.buffer.append(data) }
                guard error == nil else { connection.cancel(); return }
                if state.isWebSocket {
                    self.takeWebSocketFrames(connection, state: state)
                    if state.open { self.receive(connection, state: state) }
                    return
                }
                guard let headEnd = state.buffer.range(of: Data("\r\n\r\n".utf8)) else {
                    if state.buffer.count < 65536 { self.receive(connection, state: state) } else { connection.cancel() }
                    return
                }
                let head = String(decoding: state.buffer[..<headEnd.lowerBound], as: UTF8.self)
                let lines = head.components(separatedBy: "\r\n")
                let parts = lines.first?.split(separator: " ").map(String.init) ?? []
                guard parts.count >= 2 else { connection.cancel(); return }
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    let halves = line.split(separator: ":", maxSplits: 1).map(String.init)
                    if halves.count == 2 { headers[halves[0].lowercased()] = halves[1].trimmingCharacters(in: .whitespaces) }
                }
                let length = Int(headers["content-length"] ?? "0") ?? 0
                let bodyStart = headEnd.upperBound
                guard state.buffer.count >= bodyStart + length else {
                    self.receive(connection, state: state)
                    return
                }
                let bodyData = state.buffer.subdata(in: bodyStart..<(bodyStart + length))
                if headers["upgrade"]?.lowercased() == "websocket" {
                    guard let key = headers["sec-websocket-key"] else { connection.cancel(); return }
                    state.isWebSocket = true
                    state.open = true
                    let handshake = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
                    let accept = Data(handshake).base64EncodedString()
                    let reply = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
                    connection.send(content: Data(reply.utf8), completion: .idempotent)
                    self.sendWebSocket(#"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{}}}"#, on: connection)
                    state.buffer.removeSubrange(..<(bodyStart + length))
                    self.takeWebSocketFrames(connection, state: state)
                    if state.open { self.receive(connection, state: state) }
                    return
                }

                let method = parts[0]
                let target = parts[1]
                let url = URLComponents(string: target)
                let path = url?.path ?? target.split(separator: "?").first.map(String.init) ?? target
                var query: [String: String] = [:]
                for item in url?.queryItems ?? [] { query[item.name] = item.value ?? "" }
                let body = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                self.httpLog.append((method, path, query, body))
                let (status, object) = self.http(method, path, query, body)
                let payload = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
                let response = "HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(response.utf8) + payload, completion: .contentProcessed { _ in connection.cancel() })
            }
        }

        private func takeWebSocketFrames(_ connection: NWConnection, state: ConnectionState) {
            while state.buffer.count >= 2 {
                let first = state.buffer[state.buffer.startIndex]
                let second = state.buffer[state.buffer.startIndex + 1]
                var length = Int(second & 0x7f)
                var at = 2
                if length == 126 {
                    guard state.buffer.count >= 4 else { return }
                    length = Int(state.buffer[state.buffer.startIndex + 2]) << 8 | Int(state.buffer[state.buffer.startIndex + 3])
                    at = 4
                } else if length == 127 {
                    guard state.buffer.count >= 10 else { return }
                    length = 0
                    for index in 2..<10 { length = length << 8 | Int(state.buffer[state.buffer.startIndex + index]) }
                    at = 10
                }
                let masked = second & 0x80 != 0
                let maskAt = at
                if masked { at += 4 }
                guard state.buffer.count >= at + length else { return }
                var payload = Data(state.buffer.subdata(in: at..<(at + length)))
                if masked {
                    for index in payload.indices {
                        payload[index] ^= state.buffer[state.buffer.startIndex + maskAt + (index % 4)]
                    }
                }
                state.buffer.removeSubrange(..<(at + length))
                let opcode = first & 0x0f
                if opcode == 8 {
                    state.open = false
                    connection.cancel()
                    return
                }
                guard opcode == 1, let frame = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                      let method = frame["method"] as? String, let id = frame["id"] as? Int
                else { continue }
                let params = frame["params"] as? [String: Any] ?? [:]
                rpcLog.append((method, params))
                var answer: [String: Any] = ["jsonrpc": "2.0", "id": id]
                let outcome = rpc(method, params)
                if let error = outcome["error"] as? [String: Any] {
                    answer["error"] = error
                } else {
                    answer["result"] = outcome
                }
                if let data = try? JSONSerialization.data(withJSONObject: answer), let text = String(data: data, encoding: .utf8) {
                    sendWebSocket(text, on: connection)
                }
            }
        }

        private func sendWebSocket(_ text: String, on connection: NWConnection) {
            let payload = Data(text.utf8)
            var head = Data([0x81])
            if payload.count < 126 {
                head.append(UInt8(payload.count))
            } else if payload.count < 65536 {
                head.append(126)
                head.append(UInt8(payload.count >> 8))
                head.append(UInt8(payload.count & 0xff))
            } else {
                head.append(127)
                for shift in stride(from: 56, through: 0, by: -8) { head.append(UInt8((payload.count >> shift) & 0xff)) }
            }
            connection.send(content: head + payload, completion: .idempotent)
        }

        private final class ConnectionState: @unchecked Sendable {
            var buffer = Data()
            var isWebSocket = false
            var open = true
        }
    }

    private func makeClient(
        rpc: @escaping SetupServer.RPCResponder,
        http: @escaping SetupServer.HTTPResponder
    ) async throws -> (SetupServer, GatewayClient) {
        let (server, endpoint) = try await SetupServer.start(rpc: rpc, http: http)
        let client = GatewayClient(endpoint: endpoint, token: "t")
        await client.connect()
        return (server, client)
    }

    @Test func providerIsConfiguredReadsTheAnswerAndUnsupportedStaysUnsupported() async throws {
        let configured = LockedValue(true)
        let runtime = LockedValue<[String: Any]>(["ok": true])
        let (server, client) = try await makeClient(rpc: { method, _ in
            switch method {
            case "setup.status": ["provider_configured": configured.value]
            case "setup.runtime_check": runtime.value
            default: [:]
            }
        }, http: { _, _, _, _ in (404, [:]) })
        defer { server.stop() }
        #expect(try await client.providerIsConfigured() == true)
        configured.value = false
        #expect(try await client.providerIsConfigured() == false)

        let unsupported: SetupServer.RPCResponder = { _, _ in ["error": ["code": -32601, "message": "unknown method"]] }
        let (oldServer, oldClient) = try await makeClient(rpc: unsupported, http: { _, _, _, _ in (404, [:]) })
        defer { oldServer.stop() }
        await #expect(throws: GatewayError.unsupported(method: "setup.status")) {
            try await oldClient.providerIsConfigured()
        }
    }

    @Test func providerIsConfiguredAsksWhetherTheModelCanBeServed() async throws {
        let runtime = LockedValue<[String: Any]>(["ok": false, "error": "Hermes is not connected to any AI provider yet."])
        let (server, client) = try await makeClient(rpc: { method, _ in
            switch method {
            case "setup.status": ["provider_configured": true]
            case "setup.runtime_check": runtime.value
            default: [:]
            }
        }, http: { _, _, _, _ in (404, [:]) })
        defer { server.stop() }

        #expect(try await client.providerIsConfigured() == false)
        runtime.value = ["ok": true, "provider": "northwind", "model": "orbit-mini"]
        #expect(try await client.providerIsConfigured() == true)
        runtime.value = ["error": ["code": -32601, "message": "unknown method"]]
        #expect(try await client.providerIsConfigured() == true)
        runtime.value = ["provider": "northwind"]
        #expect(try await client.providerIsConfigured() == true)
        #expect(server.rpcParams(of: "setup.runtime_check").count == 4)
    }


    @Test func signInPollIntervalsAreClampedBeforeConversion() {
        func interval(_ seconds: Double) -> Duration {
            GatewayClient.pollInterval(.object(["poll_interval": .number(seconds)]))
        }
        #expect(interval(.nan) == .seconds(5))
        #expect(interval(.infinity) == .seconds(30))
        #expect(interval(-.infinity) == .seconds(1))
        #expect(interval(-4) == .seconds(1))
        #expect(interval(0.2) == .seconds(1))
        #expect(interval(1_000_000) == .seconds(30))
    }

    @Test func providersAreSignInsFirstWithNousFirstThenKeyRowsAndTheRestDropped() async throws {
        let (server, client) = try await makeClient(rpc: { method, _ in
            guard method == "model.options" else { return [:] }
            return ["providers": [
                ["slug": "nous", "name": "Nous key duplicate", "authenticated": false, "auth_type": "api_key", "key_env": "NOUS_API_KEY", "models": []],
                ["slug": "openrouter", "name": "OpenRouter", "authenticated": false, "auth_type": "api_key", "key_env": "OPENROUTER_API_KEY", "docs_url": "https://keys.example", "models": []],
                ["slug": "vertex", "name": "Vertex", "authenticated": false, "auth_type": "vertex", "key_env": "", "models": []],
                ["slug": "noenv", "name": "No env", "authenticated": false, "auth_type": "api_key", "key_env": "", "models": []],
                ["slug": "signed", "name": "Signed", "authenticated": true, "auth_type": "api_key", "key_env": "SIGNED_KEY", "models": ["m"]],
            ]]
        }, http: { _, path, _, _ in
            guard path == "/api/providers/oauth" else { return (404, [:]) }
            return (200, ["providers": [
                ["id": "zeta", "name": "Zeta", "flow": "device_code", "docs_url": "file:///etc/passwd"],
                ["id": "nous", "name": "Nous Portal", "flow": "device_code", "docs_url": "https://nous.example"],
                ["id": "alpha", "name": "Alpha", "flow": "pkce", "docs_url": "https://alpha.example"],
                ["id": "outside", "name": "Outside", "flow": "external", "docs_url": "https://outside.example"],
            ]])
        })
        defer { server.stop() }
        let providers = try await client.setupProviders()
        #expect(providers.map(\.id) == ["nous", "zeta", "alpha", "openrouter"])
        #expect(providers.map(\.way) == [.deviceCode, .deviceCode, .pastedCode, .key(env: "OPENROUTER_API_KEY")])
        #expect(providers.first?.helpURL?.absoluteString == "https://nous.example")
        #expect(providers[1].helpURL == nil)
        #expect(server.rpcParams(of: "model.options").first?["include_unconfigured"] as? Bool == true)
    }

    @Test func aMissingOAuthCatalogLeavesTheKeyRows() async throws {
        let (server, client) = try await makeClient(rpc: { method, _ in
            guard method == "model.options" else { return [:] }
            return ["providers": [
                ["slug": "openai", "name": "OpenAI API", "authenticated": false, "auth_type": "api_key", "key_env": "OPENAI_API_KEY", "models": []],
            ]]
        }, http: { _, _, _, _ in (404, [:]) })
        defer { server.stop() }
        let providers = try await client.setupProviders()
        #expect(providers == [SetupProvider(id: "openai", name: "OpenAI API", way: .key(env: "OPENAI_API_KEY"))])
    }

    @Test func signInStartsStatusesAndSubmissionAreRead() async throws {
        let statuses: [[String: Any]] = [
            ["status": "pending"],
            ["status": "approved", "model": "m1"],
            ["status": "error", "error_message": "No good."],
            ["status": "expired"],
            ["status": "cancelled"],
        ]
        let answers = LockedBox<[String: Any]>(statuses)
        let (server, client) = try await makeClient(rpc: { _, _ in [:] }, http: { method, path, _, body in
            if path == "/api/providers/oauth/nous/start" { return (200, ["session_id": "s1", "flow": "device_code", "user_code": "SECRET-CODE", "verification_url": "https://verify.example", "poll_interval": 1.25]) }
            if path == "/api/providers/oauth/claude/start" { return (200, ["session_id": "s2", "flow": "pkce", "auth_url": "https://auth.example", "poll_interval": 1.5]) }
            if path.hasPrefix("/api/providers/oauth/nous/poll/") { return (200, answers.next() ?? ["status": "pending"]) }
            if path == "/api/providers/oauth/nous/submit" {
                return body["code"] as? String == "good"
                    ? (200, ["ok": true, "status": "approved", "model": "m2"])
                    : (200, ["ok": false, "status": "error", "error_message": "Bad code."])
            }
            return (404, [:])
        })
        defer { server.stop() }

        let device = try await client.startSignIn("nous")
        guard case .deviceCode(session: "s1", code: "SECRET-CODE", page: let page, pollEvery: let every) = device else {
            Issue.record("Device-code start was not read: \(device)")
            return
        }
        #expect(page.absoluteString == "https://verify.example")
        #expect(every == .milliseconds(1250))
        let pasted = try await client.startSignIn("claude")
        #expect(pasted == .pastedCode(session: "s2", page: try #require(URL(string: "https://auth.example")), pollEvery: .milliseconds(1500)))

        #expect(try await client.signInStatus("nous", session: "s1", wait: .seconds(7)) == .pending)
        #expect(try await client.signInStatus("nous", session: "s1") == .approved(model: "m1"))
        #expect(try await client.signInStatus("nous", session: "s1") == .failed("No good."))
        #expect(try await client.signInStatus("nous", session: "s1") == .expired)
        #expect(try await client.signInStatus("nous", session: "s1") == .cancelled)
        #expect(server.httpRequests(to: "/api/providers/oauth/nous/poll/s1").first?.query["wait"] == "7")
        #expect(try await client.submitSignInCode("good", provider: "nous", session: "s1") == .approved(model: "m2"))
        #expect(try await client.submitSignInCode("bad", provider: "nous", session: "s1") == .failed("Bad code."))

        let written = String(describing: device)
        #expect(!written.contains("SECRET-CODE"))
        #expect(written.contains("<redacted>"))
    }


    @Test func nonWebSignInPagesAreRefusedForBothFlows() async throws {
        let page = LockedValue("file:///etc/passwd")
        let (server, client) = try await makeClient(rpc: { _, _ in [:] }, http: { _, path, _, _ in
            if path == "/api/providers/oauth/nous/start" {
                return (200, ["session_id": "s1", "flow": "device_code", "user_code": "SECRET-CODE", "verification_url": page.value, "poll_interval": 1.25])
            }
            if path == "/api/providers/oauth/claude/start" {
                return (200, ["session_id": "s2", "flow": "pkce", "auth_url": page.value, "poll_interval": 1.5])
            }
            return (404, [:])
        })
        defer { server.stop() }

        for provider in ["nous", "claude"] {
            for address in ["file:///etc/passwd", "javascript:alert(1)"] {
                page.value = address
                await #expect(throws: GatewayError.unexpectedReply(method: "oauth.start")) {
                    try await client.startSignIn(provider)
                }
            }
        }

        page.value = "HTTPS://verify.example/"
        guard case .deviceCode(_, _, let upper, _) = try await client.startSignIn("nous") else {
            Issue.record("An upper-case HTTPS address was not accepted")
            return
        }
        #expect(upper.scheme?.lowercased() == "https")
    }

    @Test func keyChecksAndSavingSendTheRightFields() async throws {
        let checks = LockedBox([
            ["ok": false, "reachable": true, "message": "Refused."] as [String: Any],
            ["ok": false, "reachable": false] as [String: Any],
            ["ok": true, "reachable": false] as [String: Any],
            ["ok": true, "reachable": true] as [String: Any],
            ["ok": true] as [String: Any],
        ])
        let saveRow = LockedValue<[String: Any]>(["slug": "openrouter", "authenticated": true, "models": ["first", "second"], "featured_models": ["featured"]])
        let (server, client) = try await makeClient(rpc: { method, _ in
            method == "model.save_key" ? ["provider": saveRow.value] : [:]
        }, http: { _, path, _, _ in
            path == "/api/providers/validate" ? (200, checks.next() ?? ["ok": true, "reachable": true]) : (404, [:])
        })
        defer { server.stop() }

        #expect(try await client.checkKey("bad", env: "OPENROUTER_API_KEY") == .refused("Refused."))
        #expect(try await client.checkKey("offline", env: "OPENROUTER_API_KEY") == .notChecked)
        #expect(try await client.checkKey("unchecked", env: "OPENROUTER_API_KEY") == .notChecked)
        #expect(try await client.checkKey("good", env: "OPENROUTER_API_KEY") == .accepted)
        #expect(try await client.checkKey("also-good", env: "OPENROUTER_API_KEY") == .accepted)
        let validate = server.httpRequests(to: "/api/providers/validate")
        let firstValidate = try #require(validate.first)
        #expect(firstValidate.body["key"] as? String == "OPENROUTER_API_KEY")
        #expect(firstValidate.body["value"] as? String == "bad")

        #expect(try await client.saveKey("secret-key", provider: "openrouter") == "featured")
        let sent = try #require(server.rpcParams(of: "model.save_key").last)
        #expect(sent["slug"] as? String == "openrouter")
        #expect(sent["api_key"] as? String == "secret-key")
        saveRow.value = ["slug": "openrouter", "authenticated": true, "models": [["id": "object-id"]]]
        #expect(try await client.saveKey("secret-key", provider: "openrouter") == "object-id")
        saveRow.value = ["slug": "openrouter", "authenticated": true, "models": []]
        #expect(try await client.saveKey("secret-key", provider: "openrouter") == nil)
    }

    /// A mutable value safe to hand a response closure.
    private final class LockedValue<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var held: Value
        init(_ value: Value) { held = value }
        var value: Value {
            get { lock.withLock { held } }
            set { lock.withLock { held = newValue } }
        }
    }

    /// A small locked box so a response closure can hand out a sequence.
    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Value]
        init(_ values: [Value]) { self.values = values }
        func next() -> Value? { lock.withLock { values.isEmpty ? nil : values.removeFirst() } }
    }
}
