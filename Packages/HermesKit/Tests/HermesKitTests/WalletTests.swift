import CryptoKit
import Foundation
import Testing
@testable import HermesKit

@Suite(.timeLimit(.minutes(1)))
struct WalletTests {
    private static let method = "plugin.hermie-device.wallet"
    private static let greeting = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"session_authority":true}}}"#
    private static let roster = #"{"install_id":"fixture-one","profiles":[{"name":"default"}]}"#

    @Test func refusesUnsafeRoutesAndUnexpectedFields() async throws {
        for address in ["http://203.0.113.9", "http://010.0.0.5"] {
            let client = GatewayClient(endpoint: try #require(GatewayEndpoint(address)), token: "demo")
            #expect(await !client.connectionIsTrusted())
            await #expect(throws: WalletError.unavailable) {
                try await client.wallet(.init(op: "list"), profile: "default")
            }
        }
        for address in ["https://example.org", "http://192.168.2.1", "http://100.123.30.19:9119"] {
            let client = GatewayClient(endpoint: try #require(GatewayEndpoint(address)), token: "demo")
            #expect(await client.connectionIsTrusted())
        }
        let (gateway, endpoint) = try await FakeGateway.start()
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        await #expect(throws: WalletError.unavailable) {
            try await client.wallet(.init(op: "list"), profile: "default")
        }
        for request in [
            WalletRequest(op: "remove", id: "one"),
            WalletRequest(op: "default", revision: "one"),
            WalletRequest(op: "get"),
            WalletRequest(op: "get", id: ""),
            WalletRequest(op: "get", revision: "one", id: "home"),
            WalletRequest(op: "get", id: "home", kind: .address),
            WalletRequest(op: "save", revision: "one", kind: .card, label: "Personal", fields: ["cvc": "12"]),
            WalletRequest(op: "save", revision: "one", kind: .card, label: "Personal", fields: ["cvv": "123"]),
            WalletRequest(op: "save", revision: "one", kind: .address, label: "Home", fields: ["number": "123"])
        ] {
            await #expect(throws: WalletError.invalid) { try await client.wallet(request, profile: "default") }
        }
        // A sealed address read, optional card CVC, and optional contact fields pass local validation.
        for request in [
            WalletRequest(op: "get", id: "home"),
            WalletRequest(op: "save", revision: "one", kind: .card, label: "Personal", fields: ["cvc": "847"]),
            WalletRequest(op: "save", revision: "one", kind: .address, label: "Home",
                          fields: ["recipient": "Alex Sample", "line1": "12 Fictional Lane",
                                   "city": "Chicago", "country": "US", "postal": "60601",
                                   "email": "sample@example.org", "phone": "+1 (555) 010-0100"])
        ] {
            await #expect(throws: WalletError.unavailable) { try await client.wallet(request, profile: "default") }
        }
        #expect(gateway.methods.isEmpty)
        await client.disconnect()
    }

    @Test func itemVersionsDecodeWithOrWithoutTheNewField() throws {
        let decoder = JSONDecoder()
        func item(_ json: String) throws -> WalletItem {
            try decoder.decode(WalletItem.self, from: Data(json.utf8))
        }
        let plain = try item(#"{"id":"home","kind":"address","label":"Home","summary":"Chicago","isDefault":true}"#)
        #expect(plain.version.isEmpty)
        let versioned = try item(#"""
        {"id":"home","kind":"address","label":"Home","summary":"Chicago","isDefault":true,"version":"0123456789abcdef"}
        """#)
        #expect(versioned.version == "0123456789abcdef")
        #expect(versioned != plain)
        #expect(try decoder.decode(WalletItem.self, from: JSONEncoder().encode(versioned)) == versioned)
        #expect(WalletItem(id: "home", kind: .address, label: "Home", summary: "Chicago",
                           isDefault: true).version.isEmpty)

        let detail = try decoder.decode(WalletAddressDetail.self, from: Data(#"""
        {"id":"home","kind":"address","label":"Home","version":"0123456789abcdef",
         "fields":{"recipient":"Alex Sample","line1":"12 Fictional Lane","city":"Chicago"}}
        """#.utf8))
        #expect(detail.kind == .address && detail.fields["city"] == "Chicago")
        #expect(detail.version == versioned.version)
    }

    @Test func missingIdentityProfileOrPluginCannotSendABox() async throws {
        let (gateway, endpoint) = try await FakeGateway.start(greeting: Self.greeting) { id, method in
            let result = method == "profiles.list" ? Self.roster : "{}"
            return [#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#]
        }
        defer { gateway.stop() }
        for (token, profile) in [("", "default"), ("demo", "unknown"), ("demo", "default")] {
            let client = GatewayClient(endpoint: endpoint, token: token)
            await client.connect()
            await #expect(throws: WalletError.unavailable) {
                try await client.wallet(.init(op: "list"), profile: profile)
            }
            await client.disconnect()
        }
        let frames = gateway.params(of: Self.method)
        #expect(frames.count == 1)
        #expect(frames.first as? [String: String] == ["action": "hello", "profile": "default"])
    }

    @Test func sealedRequestFreshClientKeyAndNoRetryOnWrongDirection() async throws {
        let calls = AsyncStream.makeStream(of: Int.self)
        let (gateway, endpoint) = try await FakeGateway.start(greeting: Self.greeting) { id, method in
            if method == "profiles.list" {
                return [#"{"jsonrpc":"2.0","id":\#(id),"result":\#(Self.roster)}"#]
            }
            calls.continuation.yield(id)
            return []
        }
        defer { calls.continuation.finish(); gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        let server = Curve25519.KeyAgreement.PrivateKey()
        let pub = server.publicKey.rawRepresentation.base64EncodedString()
        let request = WalletRequest(op: "save", revision: "one", kind: .address, label: "Home",
                                    fields: ["line1": "12 Fictional Lane", "city": "Chicago"])
        #expect(!String(reflecting: request).contains("Fictional"))
        var keys = Set<String>()
        var iterator = calls.stream.makeAsyncIterator()
        for direction in ["response", "request"] {
            let task = Task { try await client.wallet(request, profile: "default") }
            let hello = try #require(await iterator.next())
            gateway.push(#"{"jsonrpc":"2.0","id":\#(hello),"result":{"version":1,"key":"\#(pub)"}}"#)
            let boxID = try #require(await iterator.next())
            let params = try #require(gateway.params(of: Self.method).last as? [String: String])
            #expect(Set(params.keys) == ["action", "profile", "client", "box"])
            #expect(params["action"] == "box" && params["profile"] == "default")
            let key = try #require(params["client"])
            keys.insert(key)
            let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: #require(Data(base64Encoded: key)))
            let shared = try server.sharedSecretFromKeyAgreement(with: peer)
            let secret = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(),
                sharedInfo: Data("hermie-wallet-v1:default".utf8), outputByteCount: 32)
            let encoded = try #require(params["box"])
            let box = try AES.GCM.SealedBox(combined: #require(Data(base64Encoded: encoded)))
            let plain = try AES.GCM.open(box, using: secret, authenticating: Data("request".utf8))
            let clear = try JSONDecoder().decode(JSONValue.self, from: plain)
            #expect(clear["fields"]?["line1"] == .string("12 Fictional Lane"))
            let snapshot = WalletSnapshot(revision: "two", items: [])
            let sealed = try AES.GCM.seal(JSONEncoder().encode(snapshot), using: secret, authenticating: Data(direction.utf8))
            let response = try #require(sealed.combined).base64EncodedString()
            gateway.push(#"{"jsonrpc":"2.0","id":\#(boxID),"result":{"box":"\#(response)"}}"#)
            if direction == "response" {
                #expect(try await task.value == snapshot)
            } else {
                await #expect(throws: WalletError.unavailable) { try await task.value }
            }
        }
        #expect(keys.count == 2)
        #expect(gateway.params(of: Self.method).count == 4)
        await client.disconnect()
    }

    private final class Login: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let url = request.url!
            let body = url.path == "/api/auth/ws-ticket" ? #"{"ticket":"demo"}"# :
                #"{"user_id":"second","access_token":"new","refresh_token":"next","expires_at":4102444800}"#
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    @Test func restoredLoginPinsTheRenewedUserWhenObtainingTheTicket() async throws {
        let (gateway, endpoint) = try await FakeGateway.start(greeting: Self.greeting) { id, _ in
            [#"{"jsonrpc":"2.0","id":\#(id),"result":\#(Self.roster)}"#]
        }
        defer { gateway.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Login.self]
        let http = URLSession(configuration: configuration)
        defer { http.invalidateAndCancel() }
        let saved = SignedIn(accessToken: "", refreshToken: "refresh", expiresAt: .distantPast,
                             provider: "sample", userID: "saved-username")
        let session = SignedInSession(saved, at: endpoint, session: http)
        let client = GatewayClient(endpoint: endpoint, credential: .signedIn(session))
        await client.connect()
        _ = try await client.listBots()
        #expect(await session.userID == "second")
        let generation = await client.sockets
        _ = try await client.walletIdentity(on: generation, profile: "default")
        await client.disconnect()
    }

    @Test func accountChangedByRenewalCannotUseThePreviousAccountsSocket() async throws {
        let (gateway, endpoint) = try await FakeGateway.start(greeting: Self.greeting) { id, method in
            let result = method == "profiles.list" ? Self.roster : "{}"
            return [#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#]
        }
        defer { gateway.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Login.self]
        let http = URLSession(configuration: configuration)
        defer { http.invalidateAndCancel() }
        let initial = SignedIn(accessToken: "old", refreshToken: "refresh", expiresAt: .distantFuture,
                               provider: "sample", userID: "first")
        let session = SignedInSession(initial, at: endpoint, session: http)
        let client = GatewayClient(endpoint: endpoint, credential: .signedIn(session))
        await client.connect()
        _ = try await client.listBots()
        #expect(try await session.renew().userID == "second")
        await #expect(throws: WalletError.unavailable) {
            try await client.wallet(.init(op: "list"), profile: "default")
        }
        #expect(gateway.params(of: Self.method).isEmpty)
        await client.disconnect()
        await client.connect()
        await #expect(throws: WalletError.unavailable) {
            try await client.wallet(.init(op: "list"), profile: "default")
        }
        #expect(gateway.params(of: "profiles.list").count == 2)
        #expect(gateway.params(of: Self.method).count == 1)
        await client.disconnect()
    }

    @Test func changedInstallationDuringHelloStopsBeforeSendingFields() async throws {
        let calls = AsyncStream.makeStream(of: Int.self)
        let (gateway, endpoint) = try await FakeGateway.start(greeting: Self.greeting) { id, method in
            if method == "profiles.list" {
                let result = id == 1 ? Self.roster : Self.roster.replacingOccurrences(of: "fixture-one", with: "fixture-two")
                return [#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#]
            }
            calls.continuation.yield(id)
            return []
        }
        defer { calls.continuation.finish(); gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        let task = Task { try await client.wallet(.init(op: "remove", revision: "one", id: "a"), profile: "default") }
        var iterator = calls.stream.makeAsyncIterator()
        let hello = try #require(await iterator.next())
        _ = try await client.listBots()
        let pub = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        gateway.push(#"{"jsonrpc":"2.0","id":\#(hello),"result":{"version":1,"key":"\#(pub)"}}"#)
        await #expect(throws: WalletError.unavailable) { try await task.value }
        #expect(gateway.params(of: Self.method).count == 1)
        await client.disconnect()
    }

    // Set HERMIE_WALLET_PYTHON to a Python with cryptography to exercise the real plugin channel.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["HERMIE_WALLET_PYTHON"] != nil))
    func pythonPluginAndCheckout() async throws {
        let python = try #require(ProcessInfo.processInfo.environment["HERMIE_WALLET_PYTHON"])
        let gateway = try await RegularChatTests.PretendGateway(mode: "authority", walletPython: python)
        defer { withExtendedLifetime(gateway) {} }
        let client = try await gateway.connectedClient()
        let other = try await gateway.connectedClient()
        func wallet(_ request: WalletRequest) async throws -> WalletSnapshot {
            try await client.wallet(request, profile: "default")
        }
        let snapshot = try await wallet(.init(op: "list"))
        #expect(snapshot.items.map(\.id) == ["visa", "mastercard", "home", "office"])
        #expect(snapshot.items.allSatisfy { $0.version.count == 16 })
        #expect(Set(snapshot.items.map(\.version)).count == snapshot.items.count)
        let homeDetail = try await client.walletAddressDetail(id: "home", profile: "default")
        #expect(homeDetail.kind == .address && homeDetail.label == "Home")
        #expect(homeDetail.fields["city"] == "Chicago")
        #expect(homeDetail.version == snapshot.items.first { $0.id == "home" }?.version)
        await #expect(throws: WalletError.invalid) {
            try await client.walletAddressDetail(id: "visa", profile: "default")
        }
        await #expect(throws: WalletError.invalid) {
            try await client.walletAddressDetail(id: "missing", profile: "default")
        }
        let chat = try #require(try await client.listBots().first?.chat)
        let live = try await client.openChat(chat, profile: "default")
        func reply(_ text: String, hidden: Bool = false) async throws -> String {
            let events = await client.events()
            try await client.send(text, in: live, profile: "default", hidden: hidden)
            for await event in events where event.type == "message.complete" {
                return try #require(event.payload["text"]?.stringValue)
            }
            throw GatewayError.notConnected
        }
        #expect(try await reply("Add a card") == "::wallet{kind=card}")
        #expect(try await reply("Add an address") == "::wallet{kind=address}")
        let initial = try await reply("Order the book")
        #expect(initial.contains("Home · Tomorrow | Visa 4242") && initial.contains("USD 19.33"))
        func change(_ kind: String, _ id: String) async throws -> String {
            let request = """
            Hermie checkout change 012345abcdef
            {"kind":"\(kind)","id":"\(id)","revision":"\(snapshot.revision)"}
            Keep the other choice unchanged.
            """
            return try await reply(request, hidden: true)
        }
        let office = try await change("address", "office")
        #expect(office.contains("::purchase{id=book}") && office.contains("Office · Tomorrow | Visa 4242"))
        let work = try await change("card", "mastercard")
        #expect(work.contains("Office · Tomorrow | Mastercard 1234") && work.contains("USD 19.24"))
        let home = try await change("address", "home")
        #expect(home.contains("Home · Tomorrow | Mastercard 1234") && home.contains("USD 19.33"))
        #expect(try await wallet(.init(op: "list")) == snapshot)
        let fields = ["number": "4242424242424242", "expiry": "12/39", "name": "Alex Sample", "postal": "60601"]
        let saved = try await wallet(.init(op: "save", revision: snapshot.revision, kind: .card,
                                           label: "Spare", makeDefault: true, fields: fields))
        let new = try #require(saved.items.last)
        #expect(new.isDefault && new.summary == "Visa 4242")
        #expect(try await other.wallet(.init(op: "list"), profile: "default") == saved)
        await #expect(throws: WalletError.stale) {
            try await other.wallet(.init(op: "remove", revision: snapshot.revision, id: new.id), profile: "default")
        }
        await #expect(throws: WalletError.invalid) {
            try await wallet(.init(op: "save", revision: saved.revision, kind: .card, label: "Invalid", fields: [:]))
        }
        let renamed = try await wallet(.init(op: "save", revision: saved.revision, id: new.id, kind: .card, label: "Trips"))
        #expect(renamed.items.last?.summary == new.summary && renamed.items.last?.label == "Trips")
        #expect(renamed.items.last?.version != new.version)
        #expect(renamed.items.filter { $0.id != new.id } == saved.items.filter { $0.id != new.id })
        let reset = try await wallet(.init(op: "default", revision: renamed.revision, id: "visa"))
        #expect(reset.items.map(\.version) == renamed.items.map(\.version))
        let removed = try await wallet(.init(op: "remove", revision: reset.revision, id: new.id))
        #expect(removed.items == snapshot.items)
        let shipping = ["recipient": "Alex Sample", "line1": "12 Fictional Lane", "line2": "Apt 3",
                        "city": "Chicago", "region": "IL", "postal": "60601", "country": "US"]
        let address = try await wallet(.init(op: "save", revision: removed.revision, kind: .address,
                                             label: "Studio", fields: shipping))
        #expect(address.items.last?.summary == "Chicago")
        let studio = try #require(address.items.last)
        let contact = try await wallet(.init(op: "save", revision: address.revision, id: studio.id,
                                             kind: .address, label: "Studio",
                                             fields: shipping.merging(["email": "sample@example.org",
                                                                       "phone": "+1 312 555 0100"]) { $1 }))
        #expect(contact.items.last?.summary == "Chicago" && contact.items.last?.version != studio.version)
        let personal = try await client.walletAddressDetail(id: studio.id, profile: "default")
        #expect(personal.fields["email"] == "sample@example.org")
        #expect(personal.fields["phone"] == "+1 312 555 0100")
        #expect(personal.version == contact.items.last?.version)
        await #expect(throws: WalletError.invalid) {
            try await wallet(.init(op: "save", revision: contact.revision, id: studio.id, kind: .address,
                                   label: "Studio", fields: shipping.merging(["email": "not an email"]) { $1 }))
        }
        #expect(try await change("card", "visa").contains("changed"))
        let history = try await client.chatMessages(sessionID: chat.id, profile: "default")
        #expect(!history.contains { $0.text.contains("4242424242424242") || $0.text.contains("Alex Sample")
            || $0.text.contains("Fictional Lane") })
        await client.disconnect()
        await other.disconnect()
    }
}
