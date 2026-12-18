import Foundation
import Testing
@testable import HermesKit

@Suite(.timeLimit(.minutes(1)))
struct CheckoutTests {
    private static let method = "plugin.hermie-device.checkout"
    private static let greeting = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"session_authority":true}}}"#
    private static let digest = String(repeating: "0123456789abcdef", count: 4)

    /// Replies are handed out in order, one per checkout request.
    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [String]

        init(_ bodies: [String]) { self.bodies = bodies }

        func next() -> String {
            lock.withLock { bodies.isEmpty ? #"{"ok":false,"error":"invalid"}"# : bodies.removeFirst() }
        }
    }

    /// The exact public shape from `PurchaseGrant.to_public_dict()`.
    private static func grant(id: String, state: String = "pending") -> String {
        """
        {"id":"\(id)","merchant_origin":"https://field.example","items":"1 book",
         "delivery":"Home · Tomorrow","terms":"Tax included","card_id":"visa",
         "card_version":"card-v1","card_label":"Personal","card_summary":"Visa 4242",
         "address_id":"home","address_version":"address-v1","address_label":"Home",
         "total_cents":1924,"currency":"USD","total_display":"USD 19.24","note":"",
         "digest":"\(digest)","state":"\(state)","expires_at":1766000000.5,
         "order_ref":"","evidence_url":"","reason":"","observed_post_submit":false}
        """
    }

    private static func scripted(_ script: Script) async throws -> (FakeGateway, GatewayEndpoint) {
        try await FakeGateway.start(greeting: greeting) { id, method in
            guard method == Self.method else {
                return [#"{"jsonrpc":"2.0","id":\#(id),"result":{}}"#]
            }
            return [#"{"jsonrpc":"2.0","id":\#(id),"result":\#(script.next())}"#]
        }
    }

    @Test func fourActionsDecodeTheGrantAndSendOnlyTheContractFields() async throws {
        let pending = Self.grant(id: "grant-one")
        let authorized = Self.grant(id: "grant-two", state: "authorized")
        let script = Script([
            #"{"ok":true,"grant":\#(pending)}"#,
            #"{"ok":true,"grants":[\#(pending),\#(authorized)]}"#,
            #"{"ok":true,"grant":\#(authorized)}"#,
            #"{"ok":true,"grant":\#(authorized)}"#
        ])
        let (gateway, endpoint) = try await Self.scripted(script)
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()

        let grant = try await client.checkoutGrant(id: "grant-one", sessionID: "session-one", profile: "default")
        #expect(grant.id == "grant-one")
        #expect(grant.merchantOrigin == "https://field.example")
        #expect(grant.items == "1 book")
        #expect(grant.delivery == "Home · Tomorrow")
        #expect(grant.terms == "Tax included")
        #expect(grant.cardID == "visa" && grant.cardVersion == "card-v1")
        #expect(grant.cardLabel == "Personal" && grant.cardSummary == "Visa 4242")
        #expect(grant.addressID == "home" && grant.addressVersion == "address-v1")
        #expect(grant.addressLabel == "Home")
        #expect(grant.totalCents == 1924 && grant.currency == "USD")
        #expect(grant.totalDisplay == "USD 19.24")
        #expect(grant.note.isEmpty && grant.digest == Self.digest)
        #expect(grant.state == "pending" && grant.expiresAt == 1_766_000_000.5)
        #expect(grant.orderRef.isEmpty && grant.evidenceUrl.isEmpty && grant.reason.isEmpty)

        let list = try await client.checkoutGrants(sessionID: "session-one", profile: "default")
        #expect(list.map(\.id) == ["grant-one", "grant-two"])
        #expect(list.last?.state == "authorized")

        let spent = try await client.authorizeCheckout(id: "grant-two", digest: Self.digest,
                                                        sessionID: "session-one", profile: "default")
        #expect(spent.id == "grant-two" && spent.state == "authorized")
        let cancelled = try await client.cancelCheckout(id: "grant-two", sessionID: "session-one", profile: "default")
        #expect(cancelled.id == "grant-two")

        let params = gateway.params(of: Self.method)
        #expect(params.count == 4)
        #expect(params[0] as? [String: String] == ["profile": "default", "action": "get", "session_id": "session-one",
                                                    "id": "grant-one"])
        #expect(params[1] as? [String: String] == ["profile": "default", "action": "list",
                                                    "session_id": "session-one"])
        #expect(params[2] as? [String: String] == ["profile": "default", "action": "authorize", "session_id": "session-one",
                                                    "id": "grant-two", "digest": Self.digest])
        #expect(params[3] as? [String: String] == ["profile": "default", "action": "cancel", "session_id": "session-one",
                                                    "id": "grant-two"])
        await client.disconnect()
    }

    @Test func hostRefusalsMapToTypedErrors() async throws {
        let settled = Self.grant(id: "grant-one", state: "authorized")
        let cases: [(String, CheckoutError)] = [
            (#"{"ok":false,"error":"not_found"}"#, .notFound),
            (#"{"ok":false,"error":"wallet_item_stale"}"#, .walletItemStale),
            (#"{"ok":false,"error":"expired"}"#, .expired),
            (#"{"ok":false,"error":"digest_mismatch"}"#, .digestMismatch),
            (#"{"ok":false,"error":"invalid"}"#, .invalid),
            (#"{"ok":false,"error":"already_authorized"}"#, .alreadySettled("authorized")),
            (#"{"ok":false,"error":"already_submitted"}"#, .alreadySettled("submitted")),
            (#"{"ok":false,"error":"origin_mismatch"}"#, .unavailable),
            (#"{"ok":false}"#, .unavailable),
            (#"{"ok":false,"grant":\#(settled),"error":null}"#, .alreadySettled("authorized")),
            ("[1,2]", .unavailable)
        ]
        let script = Script(cases.map(\.0))
        let (gateway, endpoint) = try await Self.scripted(script)
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        for (_, expected) in cases {
            await #expect(throws: expected) {
                _ = try await client.authorizeCheckout(id: "grant-one", digest: Self.digest,
                                                       sessionID: "session-one", profile: "default")
            }
        }
        #expect(gateway.params(of: Self.method).count == cases.count)
        await client.disconnect()
    }

    @Test func cancelRaceReportsTheSettledStateInsteadOfAnErrorString() async throws {
        let script = Script([#"{"ok":false,"grant":\#(Self.grant(id: "grant-one", state: "authorized"))}"#])
        let (gateway, endpoint) = try await Self.scripted(script)
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        await #expect(throws: CheckoutError.alreadySettled("authorized")) {
            _ = try await client.cancelCheckout(id: "grant-one", sessionID: "session-one", profile: "default")
        }
        #expect(gateway.params(of: Self.method).count == 1)
        #expect(gateway.params(of: Self.method).first as? [String: String]
                == ["profile": "default", "action": "cancel", "session_id": "session-one", "id": "grant-one"])
        await client.disconnect()
    }

    @Test func unsafeTransportAndANonAuthoritySocketNeverSend() async throws {
        for address in ["http://203.0.113.9", "http://010.0.0.5"] {
            let client = GatewayClient(endpoint: try #require(GatewayEndpoint(address)), token: "demo")
            #expect(await !client.connectionIsTrusted())
            await #expect(throws: CheckoutError.unavailable) {
                _ = try await client.checkoutGrant(id: "grant-one", sessionID: "session-one", profile: "default")
            }
            await #expect(throws: CheckoutError.unavailable) {
                _ = try await client.checkoutGrants(sessionID: "session-one", profile: "default")
            }
        }
        // The default greeting never claims the session authority route.
        let (gateway, endpoint) = try await FakeGateway.start()
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        await #expect(throws: CheckoutError.unavailable) {
            _ = try await client.checkoutGrant(id: "grant-one", sessionID: "session-one", profile: "default")
        }
        await #expect(throws: CheckoutError.unavailable) {
            _ = try await client.authorizeCheckout(id: "grant-one", digest: Self.digest,
                                                    sessionID: "session-one", profile: "default")
        }
        await #expect(throws: CheckoutError.unavailable) {
            _ = try await client.cancelCheckout(id: "grant-one", sessionID: "session-one", profile: "default")
        }
        #expect(gateway.methods.isEmpty)
        await client.disconnect()
    }

    @Test func malformedProfilesAndEmptyIdentifiersAreRefusedBeforeAnyRequest() async throws {
        let client = GatewayClient(endpoint: try #require(GatewayEndpoint("https://example.org")),
                                   token: "demo")
        #expect(await client.connectionIsTrusted())
        for profile in ["", "Default", "two words", "a/b", String(repeating: "a", count: 65)] {
            await #expect(throws: CheckoutError.invalid) {
                _ = try await client.checkoutGrant(id: "grant-one", sessionID: "session-one", profile: profile)
            }
        }
        await #expect(throws: CheckoutError.invalid) {
            _ = try await client.checkoutGrant(id: "", sessionID: "session-one", profile: "default")
        }
        await #expect(throws: CheckoutError.invalid) {
            _ = try await client.checkoutGrants(sessionID: "", profile: "default")
        }
        await #expect(throws: CheckoutError.invalid) {
            _ = try await client.authorizeCheckout(id: "", digest: Self.digest, sessionID: "session-one", profile: "default")
        }
        await #expect(throws: CheckoutError.invalid) {
            _ = try await client.authorizeCheckout(id: "grant-one", digest: "", sessionID: "session-one", profile: "default")
        }
        await #expect(throws: CheckoutError.invalid) {
            _ = try await client.cancelCheckout(id: "", sessionID: "session-one", profile: "default")
        }
        // Valid input on an unconnected socket is a transport failure, never a send.
        await #expect(throws: CheckoutError.unavailable) {
            _ = try await client.checkoutGrant(id: "grant-one", sessionID: "session-one", profile: "default")
        }
    }

    @Test func aGrantThatDoesNotMatchTheRequestIsNotAccepted() async throws {
        let script = Script([
            #"{"ok":true,"grant":\#(Self.grant(id: "other"))}"#,
            #"{"ok":true}"#
        ])
        let (gateway, endpoint) = try await Self.scripted(script)
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        await #expect(throws: CheckoutError.unavailable) {
            _ = try await client.checkoutGrant(id: "grant-one", sessionID: "session-one", profile: "default")
        }
        await #expect(throws: CheckoutError.unavailable) {
            _ = try await client.checkoutGrants(sessionID: "session-one", profile: "default")
        }
        await client.disconnect()
    }
}
