import Foundation
import Testing
@testable import HermesKit

@Suite(.timeLimit(.minutes(1)))
struct ShareDeliveryTests {
    /// The main bot's chat has been compacted. Garden doesn't yet have one.
    private func gateway(authority: Bool = false, replies: [String: String] = [:]) async throws -> (FakeGateway, GatewayClient) {
        let greeting = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"session_authority":\#(authority)}}}"#
        let (gateway, endpoint) = try await FakeGateway.start(greeting: greeting) { id, method in
            let usual: String = switch method {
            case "profiles.list":
                #"{"install_id":"install-id","profiles":[{"name":"default","canonical_session":{"id":"first","resolved_id":"tip"}},{"name":"garden"}]}"#
            case "session.create", "session.resume": #"{"session_id":"live"}"#
            case "image.detach": #"{"count":0}"#
            case "image.attach_bytes": #"{"attached":true,"path":"/cache/images/p.png","mime":"image/png","name":"p.png"}"#
            case "file.attach": #"{"attached":true,"ref_text":"@file:attachments/notes.txt"}"#
            case "prompt.submit": #"{"status":"queued"}"#
            case "groups.capabilities": #"{"driver":true,"methods":["groups.list","groups.log","groups.create","groups.send","groups.attachment.upload"]}"#
            case "groups.state": #"{"room":{"room_id":"trip"}}"#
            case "groups.attachment.upload": #"{"attachment_id":"f1","kind":"image","mime":"image/png","name":"p.png"}"#
            case "groups.send": #"{"accepted":true,"event":{"seq":1,"kind":"message.user"}}"#
            default: "{}"
            }
            let reply = replies[method] ?? #""result":\#(usual)"#
            return [#"{"jsonrpc":"2.0","id":\#(id),\#(reply)}"#]
        }
        return (gateway, GatewayClient(endpoint: endpoint, token: "demo"))
    }

    private func share(
        _ client: GatewayClient, install: String? = "install-id", target: String = "default",
        text: String = "Look", files: [URL] = [], id: UUID = UUID(), beforeSubmit: @Sendable () throws -> Void = {}
    ) async -> ShareDelivery.Result {
        let result = await ShareDelivery.send(on: client, installID: install, target: target, text: text,
                                              files: files, id: id, beforeSubmit: beforeSubmit)
        #expect(await !client.isConnected)
        return result
    }

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    @Test func aLegacyPromptOpensTheTipAndDoesNotRunCommands() async throws {
        let (server, client) = try await gateway()
        defer { server.stop() }
        let text = "/undo\nhttps://example.org/@news"
        let result = await share(client, text: text) {
            #expect(server.methods == ["profiles.list", "session.resume", "image.detach"])
        }
        #expect(result == .sent)
        #expect(server.methods == ["profiles.list", "session.resume", "image.detach", "prompt.submit"])
        #expect(server.params(of: "session.resume").first?["session_id"] as? String == "tip")
        #expect(server.params(of: "image.detach").first?["path"] as? String == GatewayClient.noPicture)
        let submit = try #require(server.params(of: "prompt.submit").first)
        #expect(submit["text"] as? String == text)
        #expect(submit["session_id"] as? String == "live")
        #expect(submit["profile"] as? String == "default")
        #expect(submit["submission_id"] == nil)
    }

    @Test func legacyTextWorksWithoutPictureSupportButAnUnknownQueueBlocksIt() async throws {
        let (legacy, client) = try await gateway(replies: ["image.detach": #""error":{"code":-32601,"message":"unknown method"}"#])
        defer { legacy.stop() }
        #expect(await share(client) == .sent)
        let (broken, uncertain) = try await gateway(replies: ["image.detach": #""result":{}"#])
        defer { broken.stop() }
        #expect(await share(uncertain) == .unsent)
        #expect(!broken.methods.contains("prompt.submit"))
    }

    @Test func aFirstMessageCreatesOnlyThePermanentChat() async throws {
        let (server, client) = try await gateway(authority: true)
        defer { server.stop() }
        #expect(await share(client, target: "garden") == .sent)
        #expect(server.methods == ["profiles.list", "session.create", "session.title", "prompt.submit"])
        let creation = try #require(server.params(of: "session.create").first)
        #expect(creation["title"] as? String == botChatTitle)
        #expect(creation["hidden"] as? Bool == true)
        #expect(creation["profile"] as? String == "garden")
        #expect(server.params(of: "prompt.submit").first?["profile"] as? String == "garden")
    }

    @Test func verifiesIdentityAndDestinationBeforeSharingAnything() async throws {
        let (server, client) = try await gateway()
        defer { server.stop() }
        #expect(await share(client, install: "elsewhere") == .unsent)
        #expect(await share(client, install: nil) == .unsent)
        #expect(await share(client, target: "old-bot") == .unsent)
        #expect(await share(client, target: "group:other") == .unsent)
        #expect(server.methods == Array(repeating: "profiles.list", count: 4) + ["groups.capabilities", "groups.state"])
    }

    @Test func anOlderGatewayWithoutAnIDMustMatchANilSelection() async throws {
        let (server, client) = try await gateway(replies: ["profiles.list": #""result":{"profiles":[{"name":"default"}]}"#])
        defer { server.stop() }
        #expect(await share(client) == .unsent)
        #expect(await share(client, install: nil) == .sent)
        #expect(server.params(of: "prompt.submit").count == 1)
    }

    @Test func checksAllFilesAndTextBeforeOpeningTheConnection() async throws {
        let (server, client) = try await gateway()
        defer { server.stop() }
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("note")
        let link = dir.appendingPathComponent("link")
        try Data(count: ShareDelivery.maxFileBytes).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(await share(client, files: [file, link]) == .unsent)
        #expect(await share(client, files: [dir]) == .unsent)
        #expect(await share(client, files: Array(repeating: file, count: 5)) == .unsent)
        try Data(count: ShareDelivery.maxFileBytes + 1).write(to: file)
        #expect(await share(client, files: [file]) == .unsent)
        #expect(await share(client, text: String(repeating: "é", count: ShareDelivery.maxTextBytes)) == .unsent)
        #expect(await share(client, text: "   \n") == .unsent)
        #expect(await share(client, text: "From another app @file:notes.txt") == .unsent)
        #expect(server.methods.isEmpty)
    }

    @Test func neverStagesOrPicksUpALegacyPicture() async throws {
        let (server, client) = try await gateway(replies: ["image.detach": #""result":{"count":1}"#])
        defer { server.stop() }
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = dir.appendingPathComponent("p.png")
        try Data([1]).write(to: image)
        #expect(await share(client, files: [image]) == .unsent)
        #expect(await share(client) { Issue.record("Cannot submit with a stale picture") } == .unsent)
        #expect(server.methods == ["profiles.list", "profiles.list", "session.resume", "image.detach"])
    }

    @Test func anAuthorityPictureIsBoundToOneMessageAndAFileIsNamedByItsReference() async throws {
        let (server, client) = try await gateway(authority: true)
        defer { server.stop() }
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = dir.appendingPathComponent("p.png")
        let notes = dir.appendingPathComponent("notes.txt")
        try Data([1, 2, 3]).write(to: image)
        try Data("hi".utf8).write(to: notes)
        let result = await share(client, files: [image, notes]) {
            #expect(server.methods == ["profiles.list", "session.resume", "image.attach_bytes", "file.attach"])
        }
        #expect(result == .sent)
        let submit = try #require(server.params(of: "prompt.submit").first)
        #expect(submit["submission_id"] != nil)
        #expect(submit["text"] as? String == "Look @file:attachments/notes.txt")
        #expect(submit["attachments"] as? [[String: String]] == [["path": "/cache/images/p.png", "mime": "image/png"]])
        #expect(server.params(of: "file.attach").first?["data_url"] as? String == "data:text/plain;base64,aGk=")
        #expect(await share(client, text: "", files: [image]) == .sent)
        #expect(server.params(of: "prompt.submit").last?["text"] as? String == "[User attached image: p.png]")
    }

    @Test func persistenceFailurePreventsSubmissionToEitherDestination() async throws {
        let (server, client) = try await gateway()
        defer { server.stop() }
        for target in ["default", "group:trip"] {
            let result = await share(client, target: target) { throw CocoaError(.fileWriteUnknown) }
            #expect(result == .unsent)
        }
        #expect(server.methods == ["profiles.list", "session.resume", "image.detach", "profiles.list", "groups.capabilities", "groups.state"])
    }

    @Test func aFailedUploadDoesNotSubmitPartialContent() async throws {
        let (server, client) = try await gateway(replies: ["file.attach": #""error":{"code":5028,"message":"refused"}"#])
        defer { server.stop() }
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let notes = dir.appendingPathComponent("notes.txt")
        try Data("hi".utf8).write(to: notes)
        #expect(await share(client, files: [notes]) { Issue.record("Unexpected submission") } == .unsent)
        #expect(server.methods == ["profiles.list", "session.resume", "file.attach"])
    }

    @Test func anUnreachableGatewayNeverMarksTheDraftUncertain() async throws {
        let (endpoint, stop) = try await FakeGateway.refusing(status: 503)
        defer { stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        #expect(await share(client) { Issue.record("Unexpected submission") } == .unsent)
    }

    @Test func groupsBindFilesToStableEventAndUploadIDs() async throws {
        let (server, client) = try await gateway()
        defer { server.stop() }
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = dir.appendingPathComponent("p.png")
        try Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).write(to: image)
        let id = UUID()
        let result = await share(client, target: "group:trip", text: "", files: [image], id: id) {
            #expect(server.methods.last == "groups.attachment.upload")
        }
        #expect(result == .sent)
        let eventID = id.uuidString.lowercased()
        let upload = try #require(server.params(of: "groups.attachment.upload").first)
        #expect(upload["upload_id"] as? String == "\(eventID)-0")
        #expect(upload["kind"] as? String == "image")
        let send = try #require(server.params(of: "groups.send").first)
        #expect(send["room_id"] as? String == "trip")
        #expect(send["event_id"] as? String == eventID)
        let payload = try #require(send["payload"] as? [String: Any])
        #expect(payload["thread_id"] as? String == eventID)
        #expect((payload["attachments"] as? [[String: Any]])?.first?["attachment_id"] as? String == "f1")
    }

    @Test func refusalsAreDistinguishedFromLostAcknowledgements() async throws {
        let cases: [(String, String, ShareDelivery.Result)] = [
            ("default", #""error":{"code":4090,"message":"It may be queued."}"#, .uncertain),
            ("default", #""result":{"voice_stopped":true}"#, .unsent),
            ("default", #""error":{"code":-32601,"message":"unknown method"}"#, .unsent),
            ("group:trip", #""error":{"code":4001,"data":{"admitted":false}}"#, .unsent),
            ("group:trip", #""error":{"code":5000,"message":"Lost the owner's answer"}"#, .uncertain),
        ]
        for (target, reply, expected) in cases {
            let method = target == "default" ? "prompt.submit" : "groups.send"
            let (server, client) = try await gateway(replies: [method: reply])
            defer { server.stop() }
            #expect(await share(client, target: target) == expected)
            #expect(server.params(of: method).count == 1)
        }
    }

    @Test func aBotShareIsSubmittedOnlyOnceAfterALostReceipt() async throws {
        let gw = try await RegularChatTests.PretendGateway(mode: "interrupt")
        defer { withExtendedLifetime(gw) {} }
        let observer = try await gw.connectedClient()
        let install = try await observer.install()
        await observer.disconnect()
        let endpoint = try #require(GatewayEndpoint(gw.address))
        let result = await share(GatewayClient(endpoint: endpoint, token: "demo"), install: install,
                                 text: "lose prompt receipt")
        #expect(result == .uncertain)
        let status = try #require(URL(string: "http://\(gw.address)/api/status"))
        let (data, _) = try await GatewayClient.privateSession.data(from: status)
        let response = try JSONDecoder().decode(JSONValue.self, from: data)
        #expect(response["order"] == .array([.string("submit")]))
    }

    @Test func losingTheSocketAfterAdmissionNeverTriggersARetry() async throws {
        let gw = try await RegularChatTests.PretendGateway(mode: "groups")
        defer { withExtendedLifetime(gw) {} }
        let observer = try await gw.connectedClient()
        let install = try await observer.install()
        let endpoint = try #require(GatewayEndpoint(gw.address))
        let id = UUID()
        let result = await share(GatewayClient(endpoint: endpoint, token: "demo"), install: install,
                                 target: "group:room-weekend", text: "lost receipt", id: id)
        #expect(result == .uncertain)
        let events = try await observer.groupEvents("room-weekend")
        #expect(events.contains { $0.kind == "message.user" && $0.text == "lost receipt" })
        await observer.disconnect()
        // Checking only the log wouldn't catch a retry, since group sends are idempotent.
        let status = try #require(URL(string: "http://\(gw.address)/api/status"))
        let (data, _) = try await GatewayClient.privateSession.data(from: status)
        let response = try JSONDecoder().decode(JSONValue.self, from: data)
        #expect(response["group_sends"]?[id.uuidString.lowercased()] == .number(1))
    }
}
