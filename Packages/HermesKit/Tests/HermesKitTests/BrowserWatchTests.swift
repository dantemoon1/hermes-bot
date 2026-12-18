import Foundation
import Testing
@testable import HermesKit

@Suite(.timeLimit(.minutes(1)))
struct BrowserWatchTests {
    private static let method = "plugin.hermie-device.browser"
    private static let greeting = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"session_authority":true}}}"#
    private static let validJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]) + Data("fictional-frame".utf8)

    /// Replies are handed out in order, one per browser request.
    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [String]

        init(_ bodies: [String]) { self.bodies = bodies }

        func next() -> String {
            lock.withLock { bodies.isEmpty ? #"{"ok":false,"error":"invalid"}"# : bodies.removeFirst() }
        }
    }

    private static func scripted(_ script: Script) async throws -> (FakeGateway, GatewayEndpoint) {
        try await FakeGateway.start(greeting: greeting) { id, method in
            guard method == Self.method else {
                return [#"{"jsonrpc":"2.0","id":\#(id),"result":{}}"#]
            }
            return [#"{"jsonrpc":"2.0","id":\#(id),"result":\#(script.next())}"#]
        }
    }

    private static func update(state: String = "watching", origin: String = "https://example.test",
                               title: String = "Field notes", canTake: Bool = true,
                               controlling: Bool = false, epoch: Int = 0,
                               frameID: String? = "frame-1", jpeg: Data? = nil,
                               width: Int = 0, height: Int = 0,
                               capturedAt: Double? = nil, handedBackAt: Double? = nil,
                               cardLive: Bool = false) -> String {
        let frame = frameID.map { "\"\($0)\"" } ?? "null"
        let image = jpeg.map { "\"\($0.base64EncodedString())\"" } ?? "null"
        let captured = capturedAt.map { String($0) } ?? "null"
        let handed = handedBackAt.map { String($0) } ?? "null"
        return """
        {"ok":true,"state":"\(state)","origin":"\(origin)","title":"\(title)",
         "can_take_control":\(canTake),"controlling":\(controlling),"epoch":\(epoch),
         "frame_id":\(frame),"jpeg_b64":\(image),"width":\(width),"height":\(height),
         "captured_at":\(captured),"handed_back_at":\(handed),"card_live":\(cardLive)}
        """
    }

    @Test func everyActionDecodesTheUpdateAndSendsTheContract() async throws {
        let script = Script([
            Self.update(frameID: nil),
            Self.update(frameID: "frame-1", jpeg: Self.validJPEG, width: 1000, height: 800,
                        capturedAt: 1_766_000_000.25),
            Self.update(frameID: "frame-1", jpeg: nil, width: 1000, height: 800),
            Self.update(state: "taking", controlling: true, epoch: 1),
            Self.update(state: "taking", controlling: true, epoch: 2),
            Self.update(state: "taking", controlling: true, epoch: 2),
            Self.update(state: "taking", controlling: true, epoch: 2),
            Self.update(state: "taking", controlling: true, epoch: 2),
            Self.update(state: "taking", controlling: true, epoch: 2),
            Self.update(state: "taking", controlling: true, epoch: 2),
            Self.update(state: "taking", controlling: true, epoch: 2),
            Self.update(controlling: false, epoch: 2, frameID: nil, handedBackAt: 1_766_000_100.5, cardLive: true)
        ])
        let (gateway, endpoint) = try await Self.scripted(script)
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()

        let status = try await client.browserStatus(sessionID: "session-one", profile: "default", viewer: "viewer-one")
        #expect(status.state == .watching)
        #expect(status.origin == "https://example.test" && status.title == "Field notes")
        #expect(status.canTakeControl && !status.controlling && status.epoch == 0)
        #expect(status.frameID == nil && status.jpegData == nil)
        #expect(status.width == 0 && status.height == 0)
        #expect(status.capturedAt == nil && status.handedBackAt == nil && !status.cardLive)

        let frame = try await client.browserFrame(sessionID: "session-one", profile: "default", viewer: "viewer-one", last: nil)
        #expect(frame.jpegData == Self.validJPEG)
        #expect(frame.frameID == "frame-1")
        #expect(frame.width == 1000 && frame.height == 800)
        #expect(frame.capturedAt == 1_766_000_000.25)

        let unchanged = try await client.browserFrame(sessionID: "session-one", profile: "default", viewer: "viewer-one",
                                                      last: "frame-1", waitMs: 1500)
        #expect(unchanged.frameID == "frame-1" && unchanged.jpegData == nil && unchanged.state == .watching)

        let take = try await client.browserTakeControl(sessionID: "session-one", profile: "default", viewer: "viewer-one")
        #expect(take.state == .taking && take.controlling && take.epoch == 1)
        let forced = try await client.browserTakeControl(sessionID: "session-one", profile: "default", viewer: "viewer-one", force: true)
        #expect(forced.state == .taking && forced.controlling && forced.epoch == 2)

        let tap = try await client.browserSendInput(.tap(x: 0.5, y: 0.25), epoch: 2,
                                                    sessionID: "session-one", profile: "default", viewer: "viewer-one")
        #expect(tap.controlling && tap.epoch == 2)
        _ = try await client.browserSendInput(.scroll(x: 0.5, y: 0.75, dx: 0, dy: -0.25), epoch: 2,
                                              sessionID: "session-one", profile: "default", viewer: "viewer-one")
        _ = try await client.browserSendInput(.text("look up"), epoch: 2,
                                              sessionID: "session-one", profile: "default", viewer: "viewer-one")
        _ = try await client.browserSendInput(.key(.arrowLeft), epoch: 2,
                                              sessionID: "session-one", profile: "default", viewer: "viewer-one")
        _ = try await client.browserBack(epoch: 2, sessionID: "session-one", profile: "default", viewer: "viewer-one")
        _ = try await client.browserReload(epoch: 2, sessionID: "session-one", profile: "default", viewer: "viewer-one")
        let handed = try await client.browserHandBack(epoch: 2, sessionID: "session-one", profile: "default", viewer: "viewer-one")
        #expect(!handed.controlling && handed.epoch == 2 && handed.cardLive)
        #expect(handed.handedBackAt == 1_766_000_100.5 && handed.frameID == nil)

        let params = gateway.params(of: Self.method)
        #expect(params.count == 12)
        #expect(gateway.methods.allSatisfy { $0 == Self.method })
        #expect(params[0] as? [String: String] == [
            "profile": "default", "action": "status", "session_id": "session-one", "viewer": "viewer-one"
        ])
        #expect(params[1]["action"] as? String == "frame")
        #expect(params[1]["profile"] as? String == "default")
        #expect(params[1]["session_id"] as? String == "session-one")
        #expect(params[1]["viewer"] as? String == "viewer-one")
        #expect(params[1]["last"] == nil)
        #expect((params[1]["wait_ms"] as? NSNumber)?.intValue == 10_000)
        #expect(params[2]["action"] as? String == "frame")
        #expect(params[2]["last"] as? String == "frame-1")
        #expect((params[2]["wait_ms"] as? NSNumber)?.intValue == 1500)
        #expect(params[3]["action"] as? String == "take")
        #expect(params[3]["profile"] as? String == "default")
        #expect(params[3]["session_id"] as? String == "session-one")
        #expect(params[3]["viewer"] as? String == "viewer-one")
        #expect(params[3]["force"] as? Bool == false)
        #expect(params[4]["action"] as? String == "take" && params[4]["force"] as? Bool == true)

        #expect(params[5]["action"] as? String == "input")
        #expect((params[5]["epoch"] as? NSNumber)?.intValue == 2)
        #expect(params[5]["kind"] as? String == "tap")
        #expect((params[5]["x"] as? NSNumber)?.doubleValue == 0.5)
        #expect((params[5]["y"] as? NSNumber)?.doubleValue == 0.25)

        #expect(params[6]["kind"] as? String == "scroll")
        #expect((params[6]["dx"] as? NSNumber)?.doubleValue == 0)
        #expect((params[6]["dy"] as? NSNumber)?.doubleValue == -0.25)

        #expect(params[7]["kind"] as? String == "text" && params[7]["text"] as? String == "look up")

        #expect(params[8]["kind"] as? String == "key" && params[8]["key"] as? String == "ArrowLeft")

        #expect(params[9]["action"] as? String == "back")
        #expect((params[9]["epoch"] as? NSNumber)?.intValue == 2)
        #expect(params[10]["action"] as? String == "reload")
        #expect((params[10]["epoch"] as? NSNumber)?.intValue == 2)
        #expect(params[11]["action"] as? String == "hand_back")
        #expect((params[11]["epoch"] as? NSNumber)?.intValue == 2)
        for index in 5...11 {
            #expect(params[index]["profile"] as? String == "default")
            #expect(params[index]["session_id"] as? String == "session-one")
            #expect(params[index]["viewer"] as? String == "viewer-one")
        }
        await client.disconnect()
    }

    @Test func allKeysUseTheHostNames() {
        #expect(BrowserWatchKey.allCases.map(\.rawValue) == [
            "Enter", "Backspace", "Tab", "Escape", "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight"
        ])
    }

    @Test func hostRefusalsMapToTypedErrors() async throws {
        let script = Script([
            #"{"ok":false,"error":"busy"}"#,
            #"{"ok":false,"error":"private"}"#,
            #"{"ok":false,"error":"not_controlling"}"#,
            #"{"ok":false,"error":"stale_epoch"}"#,
            #"{"ok":false,"error":"invalid"}"#,
            #"{"ok":false,"error":"origin_mismatch"}"#,
            #"{"ok":false}"#,
            "[1,2]",
            #"{"ok":true}"#,
            #"{"ok":true,"state":"unknown"}"#
        ])
        let (gateway, endpoint) = try await Self.scripted(script)
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()

        await #expect(throws: BrowserWatchError.busy) {
            _ = try await client.browserTakeControl(sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        await #expect(throws: BrowserWatchError.private) {
            _ = try await client.browserStatus(sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        await #expect(throws: BrowserWatchError.notControlling) {
            _ = try await client.browserBack(epoch: 1, sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        await #expect(throws: BrowserWatchError.staleEpoch) {
            _ = try await client.browserSendInput(.text("hi"), epoch: 1,
                                                  sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        await #expect(throws: BrowserWatchError.invalid) {
            _ = try await client.browserReload(epoch: 1, sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        await #expect(throws: BrowserWatchError.unavailable) {
            _ = try await client.browserHandBack(epoch: 1, sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        await #expect(throws: BrowserWatchError.unavailable) {
            _ = try await client.browserFrame(sessionID: "session-one", profile: "default", viewer: "viewer-one", last: nil)
        }
        await #expect(throws: BrowserWatchError.unavailable) {
            _ = try await client.browserStatus(sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        await #expect(throws: BrowserWatchError.unavailable) {
            _ = try await client.browserStatus(sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        await #expect(throws: BrowserWatchError.unavailable) {
            _ = try await client.browserStatus(sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        #expect(gateway.params(of: Self.method).count == 10)
        await client.disconnect()
    }

    @Test func unsafeTransportAndANonAuthoritySocketNeverSend() async throws {
        for address in ["http://203.0.113.9", "http://010.0.0.5"] {
            let client = GatewayClient(endpoint: try #require(GatewayEndpoint(address)), token: "demo")
            #expect(await !client.connectionIsTrusted())
            await #expect(throws: BrowserWatchError.unavailable) {
                _ = try await client.browserStatus(sessionID: "session-one", profile: "default", viewer: "viewer-one")
            }
            await #expect(throws: BrowserWatchError.unavailable) {
                _ = try await client.browserFrame(sessionID: "session-one", profile: "default", viewer: "viewer-one", last: nil)
            }
            await #expect(throws: BrowserWatchError.unavailable) {
                _ = try await client.browserTakeControl(sessionID: "session-one", profile: "default", viewer: "viewer-one")
            }
            await #expect(throws: BrowserWatchError.unavailable) {
                _ = try await client.browserSendInput(.key(.enter), epoch: 1,
                                                      sessionID: "session-one", profile: "default", viewer: "viewer-one")
            }
            await #expect(throws: BrowserWatchError.unavailable) {
                _ = try await client.browserBack(epoch: 1, sessionID: "session-one", profile: "default", viewer: "viewer-one")
            }
            await #expect(throws: BrowserWatchError.unavailable) {
                _ = try await client.browserReload(epoch: 1, sessionID: "session-one", profile: "default", viewer: "viewer-one")
            }
            await #expect(throws: BrowserWatchError.unavailable) {
                _ = try await client.browserHandBack(epoch: 1, sessionID: "session-one", profile: "default", viewer: "viewer-one")
            }
        }
        // The default greeting never claims the session authority route.
        let (gateway, endpoint) = try await FakeGateway.start()
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        await #expect(throws: BrowserWatchError.unavailable) {
            _ = try await client.browserStatus(sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        await #expect(throws: BrowserWatchError.unavailable) {
            _ = try await client.browserFrame(sessionID: "session-one", profile: "default", viewer: "viewer-one", last: nil)
        }
        await #expect(throws: BrowserWatchError.unavailable) {
            _ = try await client.browserTakeControl(sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        await #expect(throws: BrowserWatchError.unavailable) {
            _ = try await client.browserSendInput(.key(.enter), epoch: 1,
                                                  sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        await #expect(throws: BrowserWatchError.unavailable) {
            _ = try await client.browserBack(epoch: 1, sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        await #expect(throws: BrowserWatchError.unavailable) {
            _ = try await client.browserReload(epoch: 1, sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        await #expect(throws: BrowserWatchError.unavailable) {
            _ = try await client.browserHandBack(epoch: 1, sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        #expect(gateway.methods.isEmpty)
        await client.disconnect()
    }

    @Test func malformedProfilesInputsAndIdentifiersAreRefusedBeforeAnyRequest() async throws {
        let (gateway, endpoint) = try await FakeGateway.start(greeting: Self.greeting)
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        for profile in ["", "Default", "two words", "a/b", String(repeating: "a", count: 65)] {
            await #expect(throws: BrowserWatchError.invalid) {
                _ = try await client.browserStatus(sessionID: "session-one", profile: profile, viewer: "viewer-one")
            }
        }
        await #expect(throws: BrowserWatchError.invalid) {
            _ = try await client.browserStatus(sessionID: "", profile: "default", viewer: "viewer-one")
        }
        await #expect(throws: BrowserWatchError.invalid) {
            _ = try await client.browserStatus(sessionID: "session-one", profile: "default", viewer: "")
        }
        await #expect(throws: BrowserWatchError.invalid) {
            _ = try await client.browserFrame(sessionID: "session-one", profile: "default", viewer: "viewer-one",
                                              last: nil, waitMs: -1)
        }
        await #expect(throws: BrowserWatchError.invalid) {
            _ = try await client.browserFrame(sessionID: "session-one", profile: "default", viewer: "viewer-one",
                                              last: String(repeating: "f", count: 513))
        }
        for input: BrowserWatchInput in [
            .tap(x: -0.1, y: 0.5), .tap(x: 0.5, y: 1.1), .tap(x: .nan, y: 0.5),
            .scroll(x: 0.5, y: 0.5, dx: .infinity, dy: 0),
            .text(""), .text(String(repeating: "é", count: 513))
        ] {
            await #expect(throws: BrowserWatchError.invalid) {
                _ = try await client.browserSendInput(input, epoch: 1,
                                                      sessionID: "session-one", profile: "default", viewer: "viewer-one")
            }
        }
        await #expect(throws: BrowserWatchError.invalid) {
            _ = try await client.browserSendInput(.key(.enter), epoch: -1,
                                                  sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        await #expect(throws: BrowserWatchError.invalid) {
            _ = try await client.browserBack(epoch: -1, sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        #expect(gateway.methods.isEmpty)

        // Valid input on an unconnected socket is a transport failure, never a send.
        let offline = GatewayClient(endpoint: try #require(GatewayEndpoint("https://example.org")), token: "demo")
        #expect(await offline.connectionIsTrusted())
        await #expect(throws: BrowserWatchError.unavailable) {
            _ = try await offline.browserStatus(sessionID: "session-one", profile: "default", viewer: "viewer-one")
        }
        await client.disconnect()
    }

    @Test func jpegDecodingRefusesInvalidNonJPEGAndOversizedPayloads() throws {
        let decoder = JSONDecoder()
        func decode(_ jpegField: String) throws -> BrowserWatchUpdate {
            let json = #"{"state":"watching","jpeg_b64":\#(jpegField)}"#
            return try decoder.decode(BrowserWatchUpdate.self, from: Data(json.utf8))
        }

        #expect(try decode("null").jpegData == nil)
        #expect(try decode(#""""#).jpegData == nil)
        #expect(try decode(#""not base64!!""#).jpegData == nil)
        #expect(try decode(#""\#(Data("plain text".utf8).base64EncodedString())""#).jpegData == nil)
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        #expect(try decode(#""\#(png.base64EncodedString())""#).jpegData == nil)

        var maximum = Data([0xFF, 0xD8, 0xFF])
        maximum.append(Data(count: BrowserWatchUpdate.maxJPEGBytes - maximum.count))
        #expect(maximum.count == BrowserWatchUpdate.maxJPEGBytes)
        let accepted = try decode(#""\#(maximum.base64EncodedString())""#)
        #expect(accepted.jpegData == maximum)

        var oversized = maximum
        oversized.append(0x00)
        #expect(oversized.count == BrowserWatchUpdate.maxJPEGBytes + 1)
        #expect(try decode(#""\#(oversized.base64EncodedString())""#).jpegData == nil)

        // A valid wire update decodes every field and the JPEG bytes cleanly.
        let expected = BrowserWatchUpdate(state: .taking, origin: "https://example.test", title: "Field notes",
                                          canTakeControl: true, controlling: true, epoch: 4, frameID: "frame-nine",
                                          jpegData: Self.validJPEG, width: 1000, height: 800,
                                          capturedAt: 1_766_000_000.25, handedBackAt: nil, cardLive: true)
        let wire = Data(Self.update(state: "taking", origin: "https://example.test", title: "Field notes",
                                    canTake: true, controlling: true, epoch: 4, frameID: "frame-nine",
                                    jpeg: Self.validJPEG, width: 1000, height: 800,
                                    capturedAt: 1_766_000_000.25, cardLive: true).utf8)
        let decoded = try decoder.decode(BrowserWatchUpdate.self, from: wire)
        #expect(decoded == expected)
    }

    @Test func clientDropsInvalidAndOversizedFramesWithoutFailingTheUpdate() async throws {
        var oversized = Data([0xFF, 0xD8, 0xFF])
        oversized.append(Data(count: BrowserWatchUpdate.maxJPEGBytes - oversized.count + 1))
        let script = Script([
            #"{"ok":true,"state":"watching","frame_id":"frame-1","jpeg_b64":"not base64!!"}"#,
            #"{"ok":true,"state":"watching","frame_id":"frame-2","jpeg_b64":"\#(oversized.base64EncodedString())"}"#
        ])
        let (gateway, endpoint) = try await Self.scripted(script)
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        let invalid = try await client.browserStatus(sessionID: "session-one", profile: "default", viewer: "viewer-one")
        #expect(invalid.state == .watching && invalid.frameID == "frame-1" && invalid.jpegData == nil)
        let tooBig = try await client.browserFrame(sessionID: "session-one", profile: "default", viewer: "viewer-one", last: nil)
        #expect(tooBig.state == .watching && tooBig.frameID == "frame-2" && tooBig.jpegData == nil)
        await client.disconnect()
    }
}
