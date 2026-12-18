import CryptoKit
import Foundation
import Testing
@testable import HermesKit

/// Opening what the gateway's plugin sealed, and asking the relay.
struct PushTests {
    /// The file the plugin's own tests seal against, so both agree to the byte.
    struct Vectors: Decodable {
        struct Case: Decodable {
            struct Words: Decodable { let title: String; let body: String; let to: String; let root: String?; let request: String? }
            let name: String
            let install_key: String
            let preview_key: String
            let words: Words?
            let sealed: String

            var pairing: PushPairing? {
                PushPairing(relay: URL(string: "https://relay.example.com")!, installKey: install_key, previewKey: Data(base64Encoded: preview_key)!)
            }
        }

        let opens: [Case]
        let refuses: [Case]

        static let all: Vectors = {
            let file = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Push/tests/fixtures/sealed.json")
            return try! JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
        }()
    }

    @Test(arguments: Vectors.all.opens.indices) func opensWhatThePluginSealed(_ index: Int) throws {
        let sealed = Vectors.all.opens[index]
        let pairing = try #require(sealed.pairing)
        let words = try #require(PushWords(opening: sealed.sealed, with: pairing), "\(sealed.name)")
        let expected = try #require(sealed.words)
        #expect(words.title == expected.title)
        #expect(words.body == expected.body)
        #expect(words.target == PushTarget(expected.to, root: expected.root))
        #expect(words.target != nil)
        #expect(words.request == expected.request)
    }

    @Test(arguments: ["", "srq-123", "approval:42/7"]) func requestComesOnlyFromTheSealedWords(_ id: String) throws {
        let pairing = try #require(Vectors.all.opens[0].pairing)
        let plain = #"{"v":1,"title":"A","body":"B","to":"group:room","request":"\#(id)"}"#
        let box = try AES.GCM.seal(
            Data(plain.utf8), using: SymmetricKey(data: pairing.previewKey),
            authenticating: Data("hermes-bot-preview-v1:\(pairing.installHash)".utf8))
        let store = Kept(registration: PushRegistration(pairing: pairing, gateway: "g", token: "aa"))
        let notification = ["sealed": box.combined!.base64EncodedString(), "install_hash": pairing.installHash, "request": "unsealed"]
        let words = try #require(PushWords(in: notification, from: store))
        #expect(words.target == .group("room"))
        #expect(words.request == (id.isEmpty ? nil : id))
    }

    private func opening(_ plain: String) throws -> PushWords? {
        let pairing = try #require(Vectors.all.opens[0].pairing)
        let box = try AES.GCM.seal(
            Data(plain.utf8), using: SymmetricKey(data: pairing.previewKey),
            authenticating: Data("hermes-bot-preview-v1:\(pairing.installHash)".utf8))
        return PushWords(opening: box.combined!.base64EncodedString(), with: pairing)
    }

    @Test func aCardComesOnlyAsTheAppsOwnReference() throws {
        let words = try #require(try opening(#"{"v":1,"title":"A","body":"Order ready to review","to":"bot:default","card":"a1b2c3d4e5f6"}"#))
        #expect(words.card == "a1b2c3d4e5f6")
        #expect(words.target == .bot("default"))
        // Older plugins say nothing of a card.
        #expect(try #require(try opening(#"{"v":1,"title":"A","body":"B","to":"bot:default"}"#)).card == nil)
        for bad in [#""A1B2C3D4E5F6""#, #""a1b2c3d4e5f""#, #""a1b2c3d4e5f60""#, #""g1b2c3d4e5f6""#, #""""#,
                    #"" a1b2c3d4e5f6""#, #""a1b2c3d4e5f\n""#, #""ａ1b2c3d4e5f6""#, "12", "null", "[]"] {
            let words = try #require(try opening(#"{"v":1,"title":"A","body":"B","to":"bot:default","card":\#(bad)}"#), "\(bad)")
            #expect(words.card == nil, "\(bad)")
            #expect(words.body == "B")
        }
    }

    @Test(arguments: Vectors.all.refuses.indices) func opensNothingElse(_ index: Int) throws {
        let sealed = Vectors.all.refuses[index]
        let pairing = try #require(sealed.pairing)
        #expect(PushWords(opening: sealed.sealed, with: pairing) == nil, "\(sealed.name)")
    }

    /// Sealed with the right key, and still not words.
    @Test(arguments: [#"{"v":2,"title":"A","body":"B"}"#, #"{"v":1,"title":"","body":"B"}"#, #"{"v":1,"title":"A"}"#, "[]", ""])
    func opensOnlyWords(_ plain: String) throws {
        let pairing = try #require(Vectors.all.opens[0].pairing)
        let box = try AES.GCM.seal(
            Data(plain.utf8), using: SymmetricKey(data: pairing.previewKey),
            authenticating: Data("hermes-bot-preview-v1:\(pairing.installHash)".utf8))
        #expect(PushWords(opening: box.combined!.base64EncodedString(), with: pairing) == nil)
    }

    @Test func aNotificationIsOpenedOnlyFromTheGatewayPairedWith() throws {
        let sealed = Vectors.all.opens[0]
        let pairing = try #require(sealed.pairing)
        let store = Kept(registration: PushRegistration(pairing: pairing, gateway: "g", token: "aa"))
        #expect(PushWords(in: ["sealed": sealed.sealed, "install_hash": pairing.installHash], from: store)?.title == "Trips")
        #expect(PushWords(in: ["sealed": sealed.sealed, "install_hash": String(repeating: "0", count: 64)], from: store) == nil)
        #expect(PushWords(in: ["sealed": NSNull(), "install_hash": pairing.installHash], from: store) == nil)
        #expect(PushWords(in: ["sealed": sealed.sealed, "install_hash": pairing.installHash], from: Kept()) == nil)
    }

    @Test func whereATapLeads() {
        #expect(PushTarget("bot:trips", root: nil) == .bot("trips"))
        #expect(PushTarget("group:room:7", root: nil) == .group("room:7"))
        #expect(PushTarget("chat:b", root: "a") == .chat("b", root: "a"))
        for wrong in ["", "bot", "bot:", "page:x", "bot:" + String(repeating: "x", count: 300)] {
            #expect(PushTarget(wrong, root: nil) == nil)
        }
        // A long chat goes on in a new session, before or after it was told of.
        #expect(PushTarget.chat("b", root: "a").isChat("b", root: "a"))
        #expect(PushTarget.chat("b", root: "a").isChat("c", root: "a"))
        #expect(PushTarget.chat("a", root: nil).isChat("b", root: "a"))
        #expect(!PushTarget.chat("a", root: nil).isChat("b", root: nil))
        #expect(!PushTarget.bot("a").isChat("a", root: nil))
    }

    @Test(arguments: [
        ("https://relay.example.com", true), ("https://relay.example.com/", true), ("https://relay.example.com/push", false), ("https://relay.example.com//", false), ("http://127.0.0.1:9184", true),
        ("http://relay.example.com", false), ("http://192.168.1.2", false), ("https://user@relay.example.com", false), ("https://:word@relay.example.com", false), ("http://[::1]:9184", false),
        ("https://relay.example.com?x=1", false), ("ftp://relay.example.com", false), ("relay", false),
    ]) func theInstallKeyGoesOnlyWhereItMay(_ address: String, _ mayGo: Bool) {
        let key = String(repeating: "a1", count: 32)
        #expect((PushPairing(relay: URL(string: address)!, installKey: key, previewKey: Data(count: 32)) != nil) == mayGo)
    }

    @Test func keysAreWhatTheyShouldBe() {
        let relay = URL(string: "https://relay.example.com")!, key = String(repeating: "a1", count: 32)
        #expect(PushPairing(relay: relay, installKey: key, previewKey: Data(count: 31)) == nil)
        #expect(PushPairing(relay: relay, installKey: key.uppercased(), previewKey: Data(count: 32)) == nil)
        #expect(PushPairing(relay: relay, installKey: "../../../x", previewKey: Data(count: 32)) == nil)
        let good = PushPairing(relay: relay, installKey: key, previewKey: Data(count: 32))!
        #expect(!"\(good)".contains(key) && !String(reflecting: good).contains(key))
    }

    @Test func theKeychainKeepsAndLetsGo() throws {
        let store = PushKeychain(service: "HermesBotTests.\(UUID().uuidString)", group: nil)
        let one = PushRegistration(pairing: Vectors.all.opens[0].pairing!, gateway: "g", token: "aa")
        let other = PushRegistration(pairing: Vectors.all.opens[4].pairing!, gateway: "g", token: "bb")
        #expect(store.registration == nil && store.left.isEmpty && store.unfinished == nil)
        try store.keep(unfinished: "g")
        #expect(store.unfinished == "g")
        try store.keep(unfinished: nil)
        #expect(store.unfinished == nil)
        try store.keep(one)
        try store.keep(other)
        try store.keep(left: [one])
        #expect(store.registration == other && store.left == [one])
        try store.keep(nil)
        try store.keep(nil)
        try store.keep(left: [])
        #expect(store.registration == nil && store.left.isEmpty)
    }
}

/// Keeps a registration in place of the Keychain.
final class Kept: PushStoring, @unchecked Sendable {
    var registration: PushRegistration?
    var left: [PushRegistration] = []
    var unfinished: String?
    init(registration: PushRegistration? = nil) { self.registration = registration }
    func keep(_ registration: PushRegistration?) { self.registration = registration }
    func keep(left: [PushRegistration]) { self.left = left }
    var update: PluginUpdateNote?
    func keep(unfinished: String?) { self.unfinished = unfinished }
    func keep(update: PluginUpdateNote?) { self.update = update }
}

/// What the relay is asked.
@Suite(.serialized)
struct PushRelayTests {
    final class Answering: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var status: Int? = 200
        nonisolated(unsafe) static var asked: [(String, String, String)] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            var body = Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while case let count = stream.read(&buffer, maxLength: 4096), count > 0 { body.append(contentsOf: buffer[..<count]) }
            }
            Self.asked.append((request.httpMethod ?? "", request.url!.absoluteString, String(decoding: body, as: UTF8.self)))
            guard let status = Self.status else {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    @Test func comesAndGoes() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Answering.self]
        let relay = PushRelay(session: URLSession(configuration: configuration))
        let key = String(repeating: "ab", count: 32)
        let phone = PushRegistration(
            pairing: PushPairing(relay: URL(string: "https://relay.example.com/")!, installKey: key, previewKey: Data(count: 32))!,
            gateway: "g", token: "c0ffee")
        Answering.asked = []
        Answering.status = 200
        try await relay.register(phone, app: "app.example", sandbox: true)
        try await relay.leave(phone)
        #expect(Answering.asked.map(\.0) == ["POST", "DELETE"])
        #expect(Answering.asked.map(\.1) == ["https://relay.example.com/installs/\(key)/devices", "https://relay.example.com/installs/\(key)/devices/c0ffee"])
        let said = try JSONDecoder().decode([String: String].self, from: Data(Answering.asked[0].2.utf8))
        #expect(said == ["device_token": "c0ffee", "bundle_id": "app.example", "environment": "sandbox"])

        let token = Data(repeating: 0x1d, count: 32)
        try await relay.track(phone, token: token, target: .bot("trips"), began: Date(timeIntervalSince1970: 1234.125))
        try await relay.untrack(phone, token: token)
        let activity = try #require(JSONSerialization.jsonObject(with: Data(Answering.asked[2].2.utf8)) as? [String: Any])
        #expect(activity["thread_id"] as? String == "1a709b50c7e8d0e70cbd2216ab1599e7")
        #expect(activity["started_at"] as? Int == 1234125)
        #expect(activity["device_token"] as? String == phone.token)
        #expect(activity["activity_token"] as? String == String(repeating: "1d", count: 32))
        #expect(!Answering.asked[2].2.contains("trips"))
        #expect(Answering.asked[2].1.hasSuffix("/activities"))
        #expect(Answering.asked[3].0 == "DELETE")
        #expect(Answering.asked[3].1.hasSuffix("/activities/" + String(repeating: "1d", count: 32)))

        for (status, failure) in [(400, PushRelay.Failure.refused(400)), (409, .refused(409)), (429, .unreachable), (503, .unreachable), (302, .unreachable), (nil, .unreachable)] {
            Answering.status = status
            await #expect(throws: failure) { try await relay.leave(phone) }
        }
    }
}
