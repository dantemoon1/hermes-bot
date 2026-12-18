import Foundation

/// One durable two-phase checkout proposal from the host plugin. It carries
/// references and display summaries only: no card number, expiry or security
/// code ever crosses this boundary.
public struct CheckoutGrant: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let merchantOrigin: String
    public let items: String
    public let delivery: String
    public let terms: String
    public let cardID: String
    public let cardVersion: String
    public let cardLabel: String
    public let cardSummary: String
    public let addressID: String
    public let addressVersion: String
    public let addressLabel: String
    public let totalCents: Int
    public let currency: String
    public let totalDisplay: String
    public let note: String
    public let digest: String
    public let state: String
    /// Seconds since 1970, as the host ledger records it.
    public let expiresAt: Double
    public let orderRef: String
    public let evidenceUrl: String
    public let reason: String

    public init(id: String, merchantOrigin: String, items: String, delivery: String, terms: String,
                cardID: String, cardVersion: String, cardLabel: String, cardSummary: String,
                addressID: String, addressVersion: String, addressLabel: String, totalCents: Int,
                currency: String, totalDisplay: String, note: String = "", digest: String,
                state: String = "pending", expiresAt: Double, orderRef: String = "",
                evidenceUrl: String = "", reason: String = "") {
        self.id = id
        self.merchantOrigin = merchantOrigin
        self.items = items
        self.delivery = delivery
        self.terms = terms
        self.cardID = cardID
        self.cardVersion = cardVersion
        self.cardLabel = cardLabel
        self.cardSummary = cardSummary
        self.addressID = addressID
        self.addressVersion = addressVersion
        self.addressLabel = addressLabel
        self.totalCents = totalCents
        self.currency = currency
        self.totalDisplay = totalDisplay
        self.note = note
        self.digest = digest
        self.state = state
        self.expiresAt = expiresAt
        self.orderRef = orderRef
        self.evidenceUrl = evidenceUrl
        self.reason = reason
    }

    private enum CodingKeys: String, CodingKey {
        case id, items, delivery, terms, currency, note, digest, state, reason
        case merchantOrigin = "merchant_origin"
        case cardID = "card_id"
        case cardVersion = "card_version"
        case cardLabel = "card_label"
        case cardSummary = "card_summary"
        case addressID = "address_id"
        case addressVersion = "address_version"
        case addressLabel = "address_label"
        case totalCents = "total_cents"
        case totalDisplay = "total_display"
        case expiresAt = "expires_at"
        case orderRef = "order_ref"
        case evidenceUrl = "evidence_url"
    }
}

/// A refusal from the host ledger. Messages never describe submitted values.
public enum CheckoutError: Error, Sendable, Equatable {
    case unavailable, notFound, walletItemStale, alreadySettled(String), expired, digestMismatch, invalid
}

extension GatewayClient {
    /// Read one proposal. The host refuses proposals from another profile or conversation.
    public func checkoutGrant(id: String, sessionID: String, profile: String) async throws -> CheckoutGrant {
        guard Self.checkoutID(sessionID), Self.checkoutID(id) else { throw CheckoutError.invalid }
        let reply = try await checkout(.object([
            "profile": .string(profile), "action": .string("get"), "session_id": .string(sessionID), "id": .string(id)
        ]), profile: profile)
        guard let grant = reply.grant, grant.id == id else { throw CheckoutError.unavailable }
        return grant
    }

    /// Every proposal for one stored conversation, newest first.
    public func checkoutGrants(sessionID: String, profile: String) async throws -> [CheckoutGrant] {
        guard Self.checkoutID(sessionID) else { throw CheckoutError.invalid }
        let reply = try await checkout(.object([
            "profile": .string(profile), "action": .string("list"), "session_id": .string(sessionID)
        ]), profile: profile)
        guard let grants = reply.grants else { throw CheckoutError.unavailable }
        return grants
    }

    /// Spend the one-time approval bound to this exact digest. The host has
    /// already checked the pinned card and address versions when it answers.
    public func authorizeCheckout(id: String, digest: String, sessionID: String, profile: String) async throws -> CheckoutGrant {
        guard Self.checkoutID(sessionID), Self.checkoutID(id), Self.checkoutID(digest) else { throw CheckoutError.invalid }
        let reply = try await checkout(.object([
            "profile": .string(profile), "action": .string("authorize"),
            "session_id": .string(sessionID), "id": .string(id), "digest": .string(digest)
        ]), profile: profile)
        guard let grant = reply.grant, grant.id == id else { throw CheckoutError.unavailable }
        return grant
    }

    /// Withdraw a pending proposal or unconsumed authorization.
    public func cancelCheckout(id: String, sessionID: String, profile: String) async throws -> CheckoutGrant {
        guard Self.checkoutID(sessionID), Self.checkoutID(id) else { throw CheckoutError.invalid }
        let reply = try await checkout(.object([
            "profile": .string(profile), "action": .string("cancel"), "session_id": .string(sessionID), "id": .string(id)
        ]), profile: profile)
        guard let grant = reply.grant, grant.id == id else { throw CheckoutError.unavailable }
        return grant
    }

    /// One request on the sealed, authority-bound route the wallet uses. The
    /// plugin checks the profile and item versions itself; this side refuses an
    /// unsafe transport or a socket that is not the gateway's session authority.
    private func checkout(_ params: JSONValue, profile: String) async throws -> CheckoutReply {
        guard profile.wholeMatch(of: /[a-z0-9][a-z0-9_-]{0,63}/) != nil else { throw CheckoutError.invalid }
        let route = privateRoute
        guard await connectionIsTrusted(), await sessionAuthorityOnceGreeted(),
              await permitsPrivateRequest(route) else { throw CheckoutError.unavailable }
        let response: JSONValue
        do {
            response = try await request("plugin.hermie-device.checkout", params)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw CheckoutError.unavailable
        }
        guard await permitsPrivateRequest(route), let reply = try? response.decode(CheckoutReply.self) else { throw CheckoutError.unavailable }
        if !reply.ok, let error = Self.checkoutFailure(reply.error, grant: reply.grant) {
            throw error
        }
        guard reply.ok else { throw CheckoutError.unavailable }
        return reply
    }

    /// Map the host's short reason onto a typed refusal. A cancellation that
    /// lost a race reports the settled state instead of an error string.
    private static func checkoutFailure(_ reason: String?, grant: CheckoutGrant?) -> CheckoutError? {
        switch reason {
        case "not_found": return .notFound
        case "wallet_item_stale": return .walletItemStale
        case "expired": return .expired
        case "digest_mismatch": return .digestMismatch
        case "invalid": return .invalid
        case let reason?:
            if reason.hasPrefix("already_") {
                return .alreadySettled(String(reason.dropFirst("already_".count)))
            }
        case nil: break
        }
        if let state = grant?.state, !state.isEmpty, state != "pending" {
            return .alreadySettled(state)
        }
        return nil
    }

    private static func checkoutID(_ value: String) -> Bool { !value.isEmpty && value.utf8.count <= 512 }

    private struct CheckoutReply: Decodable {
        let ok: Bool
        let grant: CheckoutGrant?
        let grants: [CheckoutGrant]?
        let error: String?
    }
}
