import Foundation
import Testing
@testable import HermesKit

@MainActor
struct DeviceReadTests {
    private let policy = JSONValue.object(["revision": .string("current")])

    private func start() async throws -> (FakeGateway, GatewayClient) {
        let greeting = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"session_authority":true}}}"#
        let (gateway, endpoint) = try await FakeGateway.start(greeting: greeting) { id, _ in
            [#"{"jsonrpc":"2.0","id":\#(id),"result":{"status":"queued"}}"#]
        }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        _ = try await client.request("profiles.list")
        return (gateway, client)
    }

    private func ask(_ gateway: FakeGateway, _ key: String, session: String = "live", profile: String = "books",
                     revision: String = "current") async throws -> [String: Any] {
        let id = UUID().uuidString
        gateway.push(#"{"jsonrpc":"2.0","id":"\#(id)","method":"plugin.request","params":{"plugin":"hermie-device","name":"read","session_id":"\#(session)","payload":{"id":"\#(key)","profile":"\#(profile)","policy":{"revision":"\#(revision)"}}}}"#)
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if let response = gateway.responses.first(where: { $0["id"] as? String == id }) { return response }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw GatewayError.notConnected
    }

    #if os(macOS)
    @Test func localMacAccessSurvivesPortChangesWithoutGivingTicketsPhoneAccess() async throws {
        let (gateway, endpoint) = try await FakeGateway.start { _,_ in [] }
        defer { gateway.stop() }
        let (other, endpoint2) = try await FakeGateway.start { _,_ in [] }
        defer { other.stop() }
        let helper = LocalHermes(command: URL(filePath: "/tmp/fictional-hermes"))
        let first = GatewayClient(endpoint: endpoint, credential: .tickets(helper))
        let second = GatewayClient(endpoint: endpoint2, credential: .tickets(helper))
        let key = try #require(await first.macAccessKey())
        #expect(await second.macAccessKey() == key)
        #expect(await first.deviceIdentity() == nil)
    }
    #endif

    @Test func queuedTurnOnlyAcceptsItsOwnHookOnce() async throws {
        let (gateway, client) = try await start()
        defer { gateway.stop() }
        let read = DeviceRead(policy: policy) { "private answer" }
        let receipt = try await client.send("question", in: LiveChat(sessionID: "live"), profile: "books", deviceRead: read)
        #expect(receipt == .queued)
        let params = try #require(gateway.params(of: "prompt.submit").first)
        #expect(params["submission_id"] as? String == "hermie-device-v1:" + read.id)
        #expect(!String(describing: params).contains("private answer"))
        for response in [try await ask(gateway, "other"), try await ask(gateway, read.id, profile: "other"),
                         try await ask(gateway, read.id, session: "other"), try await ask(gateway, read.id, revision: "old")] {
            #expect((response["error"] as? [String: Any])?["code"] as? Int == 4404)
        }
        let response = try await ask(gateway, read.id)
        let value = (response["result"] as? [String: Any])?["value"] as? [String: String]
        #expect(value == ["id": read.id, "answer": "private answer"])
        let replay = try await ask(gateway, read.id)
        #expect(replay["error"] != nil)
        await client.disconnect()
    }

    @Test func expiryRevocationSizeLimitAndDisconnect() async throws {
        let (gateway, client) = try await start()
        defer { gateway.stop() }
        for answer: String? in [nil, "", String(repeating: "é", count: 2049)] {
            let read = DeviceRead(policy: policy) { answer }
            try await client.send("question", in: LiveChat(sessionID: "live"), profile: "books", deviceRead: read)
            let response = try await ask(gateway, read.id)
            #expect(response["result"] as? [String: Bool] == ["ok": false])
        }
        let read = DeviceRead(policy: policy) { "expired" }
        try await client.send("question", in: LiveChat(sessionID: "live"), profile: "books", deviceRead: read)
        await client.expireDeviceRead(read.id)
        let late = try await ask(gateway, read.id)
        #expect(late["error"] != nil)
        let pending = DeviceRead(policy: policy) { "not sent" }
        try await client.send("question", in: LiveChat(sessionID: "live"), profile: "books", deviceRead: pending)
        await client.disconnect()
        #expect(await client.deviceReads.isEmpty)
    }
}

extension DeviceReadTests {
    @Test func guideIsNavigationOnly() async throws {
        let (gateway, client) = try await start()
        defer { gateway.stop() }
        _ = try await client.send("What can you do on my iPhone?", in: LiveChat(sessionID: "live"),
                                  profile: "books", deviceGuide: true)
        let params = try #require(gateway.params(of: "prompt.submit").first)
        let key = try #require(params["submission_id"] as? String)
        #expect(key.hasPrefix("hermie-guide-v1:"))
        #expect(UUID(uuidString: String(key.dropFirst("hermie-guide-v1:".count))) != nil)
        #expect(await client.deviceReads.isEmpty)
    }

    @Test func macToolCombinesWithRetryDeviceReadAndGuide() async throws {
        let (gateway, client) = try await start()
        defer { gateway.stop() }

        // Retry with rewind still carries hermie-mac-v1.
        let retryMac = MacTool { _ in "ok" }
        _ = try await client.send(
            "Check my messages", in: LiveChat(sessionID: "live"), profile: "books",
            rewinding: Rewind(rowID: 1, emptiesChat: false),
            fence: RewindFence(revision: 1, generation: 1),
            macTool: retryMac
        )
        let retryParams = try #require(gateway.params(of: "prompt.submit").last)
        #expect(retryParams["submission_id"] as? String == "hermie-mac-v1:" + retryMac.id)
        #expect(await client.macTurns[retryMac.id] != nil)

        // Device read + Mac tool combine on one submission_id.
        let read = DeviceRead(policy: policy) { "phone answer" }
        let bothMac = MacTool { _ in "mac answer" }
        _ = try await client.send(
            "Check both", in: LiveChat(sessionID: "live"), profile: "books",
            deviceRead: read, macTool: bothMac
        )
        let bothParams = try #require(gateway.params(of: "prompt.submit").last)
        #expect(bothParams["submission_id"] as? String == "hermie-device-v1:" + read.id + "+mac:" + bothMac.id)
        #expect(await client.deviceReads[read.id] != nil)
        #expect(await client.macTurns[bothMac.id] != nil)

        // Guide + Mac tool combine on one submission_id.
        let guideMac = MacTool { _ in "mac answer" }
        _ = try await client.send(
            "Help", in: LiveChat(sessionID: "live"), profile: "books",
            deviceGuide: true, macTool: guideMac
        )
        let guideParams = try #require(gateway.params(of: "prompt.submit").last)
        let guideSub = try #require(guideParams["submission_id"] as? String)
        #expect(guideSub.hasPrefix("hermie-guide-v1:"))
        #expect(guideSub.hasSuffix("+mac:" + guideMac.id))
        #expect(await client.macTurns[guideMac.id] != nil)

        // Hidden turns never attach macTool.
        let hiddenMac = MacTool { _ in "never" }
        _ = try await client.send(
            "Internal", in: LiveChat(sessionID: "live"), profile: "books",
            hidden: true, macTool: hiddenMac
        )
        let hiddenParams = try #require(gateway.params(of: "prompt.submit").last)
        #expect((hiddenParams["submission_id"] as? String)?.contains("mac") == false)
        #expect(await client.macTurns[hiddenMac.id] == nil)
        await client.disconnect()
    }

    @Test func phoneToolCombinesWithMacAndDispatchesRequests() async throws {
        let (gateway, client) = try await start()
        defer { gateway.stop() }

        let phone = PhoneTool { req in
            #expect(req.source == "calendar")
            #expect(req.start == "2026-12-15")
            return "phone events"
        }
        let mac = MacTool { _ in "mac data" }
        _ = try await client.send(
            "Check my week", in: LiveChat(sessionID: "live"), profile: "books",
            macTool: mac, phoneTool: phone
        )
        let params = try #require(gateway.params(of: "prompt.submit").last)
        #expect(params["submission_id"] as? String == "hermie-phone-v1:\(phone.id)+mac:\(mac.id)")
        #expect(await client.phoneTurns[phone.id] != nil)
        #expect(await client.macTurns[mac.id] != nil)

        // Dispatch a live plugin.request for "phone" and verify replay rejection.
        let callID = UUID().uuidString
        let reqID = UUID().uuidString
        gateway.push(#"{"jsonrpc":"2.0","id":"\#(reqID)","method":"plugin.request","params":{"plugin":"hermie-device","name":"phone","session_id":"live","payload":{"id":"\#(phone.id)","profile":"books","call":"\#(callID)","source":"calendar","query":"","start":"2026-12-15"}}}"#)
        let deadline = ContinuousClock.now + .seconds(3)
        var got: [String: Any]?
        while ContinuousClock.now < deadline {
            if let response = gateway.responses.first(where: { $0["id"] as? String == reqID }) { got = response; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let response = try #require(got)
        let value = (response["result"] as? [String: Any])?["value"] as? [String: String]
        #expect(value == ["call": callID, "answer": "phone events"])

        // Replaying the same call UUID returns ok: false.
        let replayID = UUID().uuidString
        gateway.push(#"{"jsonrpc":"2.0","id":"\#(replayID)","method":"plugin.request","params":{"plugin":"hermie-device","name":"phone","session_id":"live","payload":{"id":"\#(phone.id)","profile":"books","call":"\#(callID)","source":"calendar","query":""}}}"#)
        let replayDeadline = ContinuousClock.now + .seconds(3)
        var replayGot: [String: Any]?
        while ContinuousClock.now < replayDeadline {
            if let response = gateway.responses.first(where: { $0["id"] as? String == replayID }) { replayGot = response; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(replayGot?["result"] as? [String: Bool] == ["ok": false])

        await client.disconnect()
        #expect(await client.phoneTurns.isEmpty)
    }

    @Test func reRegisteringPhoneToolAfterReconnectAnswersPendingRequest() async throws {
        let (gateway, client) = try await start()
        defer { gateway.stop() }

        let original = PhoneTool { _ in "before" }
        _ = try await client.send(
            "Check my calendar", in: LiveChat(sessionID: "live"), profile: "books",
            phoneTool: original
        )
        #expect(await client.phoneTurns[original.id] != nil)

        // Simulate sleep/lock disconnect and reconnect on a fresh socket.
        await client.disconnect()
        #expect(await client.phoneTurns.isEmpty)
        await client.connect()

        // Hook runs strictly before ANY session.resume (not just openChat) so every resume path restores the phone grant first.
        let resumed = PhoneTool(id: original.id) { req in
            #expect(req.source == "calendar")
            return "after reconnect"
        }
        client.setBeforeOpenChat { current, session, profile in
            await current.registerPhoneTool(resumed, session: session, profile: profile)
        }
        _ = try await client.request("session.resume", .object(["session_id": .string("live"), "profile": .string("books")]))
        #expect(await client.phoneTurns[original.id] != nil)

        let callID = UUID().uuidString
        let reqID = UUID().uuidString
        gateway.push(#"{"jsonrpc":"2.0","id":"\#(reqID)","method":"plugin.request","params":{"plugin":"hermie-device","name":"phone","session_id":"live","payload":{"id":"\#(original.id)","profile":"books","call":"\#(callID)","source":"calendar","query":""}}}"#)
        let deadline = ContinuousClock.now + .seconds(3)
        var got: [String: Any]?
        while ContinuousClock.now < deadline {
            if let response = gateway.responses.first(where: { $0["id"] as? String == reqID }) { got = response; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let value = (got?["result"] as? [String: Any])?["value"] as? [String: String]
        #expect(value == ["call": callID, "answer": "after reconnect"])

        await client.disconnect()
    }
}
