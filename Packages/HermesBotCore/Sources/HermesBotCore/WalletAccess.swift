import Foundation
import HermesBotUI
import HermesKit

extension RosterModel {
    /// Freeze the destination when the sheet opens. A reconnect or profile
    /// change must never redirect a partially completed form.
    public func walletAccess(for target: ChatTarget? = nil, chat: ChatModel? = nil,
                             prompt: String? = nil, order: ReplyActions.Proposal? = nil) -> WalletAccess {
        let profile = target?.profile ?? "default"
        let generation = loadCount, connection = connectionID, visit = chat?.leaves
        let destination = webClient
        let sessionID = chat.flatMap { model in destination.flatMap { model.liveChat(on: $0)?.sessionID } }
            ?? target?.storedChat?.liveID
        let pins = order.flatMap { chat?.replyActions.expectedItemVersions(for: $0) } ?? [:]
        let recipient = [gatewayName, profile].compactMap { $0 }.joined(separator: " · ")
        let valid: @MainActor () -> Bool = { [weak self, weak chat] in
            guard let self, self.phase == .loaded, self.loadCount == generation,
                  self.connectionID == connection, connection != nil, self.webClient === destination else { return false }
            guard let target else { return true }
            guard let chat, chat.leaves == visit, self.openChat(for: target) === chat,
                  chat.belongs(to: target, in: self) else { return false }
            if let destination, let live = chat.liveChat(on: destination), live.sessionID != sessionID { return false }
            return true
        }
        let grant = order.flatMap { Self.checkoutGrant(of: $0.key) }
        let authorize: (@MainActor () async -> WalletAuthorizeResult)?
        let revoke: (@MainActor () async -> Void)?
        if let grant, let order {
            let reviewed = order.values
            authorize = { [weak chat] in
                guard let sessionID else { return .unavailable }
                return await Self.authorizeHostGrant(grant, review: reviewed, profile: profile,
                    sessionID: sessionID, pins: pins,
                    expectedRevision: chat?.replyActions.expectedRevision(for: order), valid: {
                        valid() && chat?.replyActions.canSubmit(order) == true && chat?.isWorking == false
                            && chat?.questions.isWaiting == false
                    }) { destination }
            }
            revoke = {
                guard let sessionID, let destination else { return }
                _ = try? await destination.cancelCheckout(id: grant, sessionID: sessionID, profile: profile)
            }
        } else {
            authorize = nil
            revoke = nil
        }
        return WalletAccess(recipient: recipient, choosing: order != nil || prompt != nil, current: order?.values ?? [],
                            expectedRevision: order.flatMap { chat?.replyActions.expectedRevision(for: $0) },
                            expectedItemVersions: pins,
                            request: { [weak self] request in
            guard valid(), let self, let client = self.webClient else { throw WalletError.unavailable }
            let snapshot = try await client.wallet(request, profile: profile)
            guard valid(), !Task.isCancelled else { throw WalletError.unavailable }
            return snapshot
        }, choose: { [weak self, weak chat] choice, revision in
            guard valid(), let self, let target, let chat, !chat.isWorking, !chat.questions.isWaiting else { return false }
            if let order {
                return chat.replyActions.revise(order, choice: choice, revision: revision,
                                                chat: chat, target: target, roster: self)
            }
            guard let prompt, chat.items.last(where: {
                switch $0 { case .bot, .user: true; default: false }
            })?.id == prompt else { return false }
            let selection = WalletChoice(item: choice, revision: revision)
            return chat.sendWalletChange(selection.message(), to: target, through: self)
        }, addressDetail: { [weak self] id in
            guard valid(), let self, let client = self.webClient else { throw WalletError.unavailable }
            let detail = try await client.walletAddressDetail(id: id, profile: profile)
            guard valid(), !Task.isCancelled else { throw WalletError.unavailable }
            return detail
        }, authorize: authorize, revoke: revoke)
    }
}

extension RosterModel {
    /// The host grant a purchase review pins, from its key. Only a key naming a UUID
    /// carries one: an older review (`purchase:book`) names no grant this app can spend.
    nonisolated static func checkoutGrant(of key: String) -> String? {
        guard key.hasPrefix("purchase:") else { return nil }
        let id = String(key.dropFirst("purchase:".count))
        return UUID(uuidString: id) == nil ? nil : id
    }

    /// Spend the one-time grant the reviewed order was priced against, so the merchant may
    /// be sent the order. Both the host's pinned card/address versions and the reviewed
    /// purchase details shown to the user (merchant, total, currency, payment, delivery)
    /// must match the fetched grant before authorization is sent.
    static func authorizeHostGrant(
        _ grantID: String, review values: [String], profile: String,
        sessionID: String, pins: [WalletKind: WalletItemPin] = [:], expectedRevision: String? = nil,
        valid: @escaping @MainActor () -> Bool,
        client: @MainActor () -> GatewayClient?
    ) async -> WalletAuthorizeResult {
        guard valid(), let client = client() else { return .unavailable }
        do {
            if pins.isEmpty, let expectedRevision {
                let snapshot = try await client.wallet(.init(op: "list"), profile: profile)
                guard valid(), !Task.isCancelled else { return .unavailable }
                guard snapshot.revision == expectedRevision else { return .stale }
            }
            let grant = try await client.checkoutGrant(id: grantID, sessionID: sessionID, profile: profile)
            guard valid(), !Task.isCancelled else { return .unavailable }
            if grant.state == "authorized",
               reviewMatchesGrant(values, grant: grant, pins: pins, allowedStates: ["authorized"]) {
                return .proceed
            }
            guard reviewMatchesGrant(values, grant: grant, pins: pins) else { return .stale }
            do {
                let authorized = try await client.authorizeCheckout(id: grant.id, digest: grant.digest,
                                                                    sessionID: sessionID, profile: profile)
                guard authorized.state == "authorized", authorized.digest == grant.digest,
                      valid(), !Task.isCancelled else {
                    _ = try? await client.cancelCheckout(id: grant.id, sessionID: sessionID, profile: profile)
                    return .unavailable
                }
                return .proceed
            } catch CheckoutError.walletItemStale {
                return .stale
            } catch {
                // Reconcile if the host committed authorizeCheckout before the RPC response was lost.
                guard let current = try? await client.checkoutGrant(id: grant.id, sessionID: sessionID, profile: profile) else {
                    return .unavailable
                }
                if current.state == "authorized", current.digest == grant.digest {
                    guard valid(), !Task.isCancelled,
                          reviewMatchesGrant(values, grant: current, pins: pins, allowedStates: ["authorized"]) else {
                        _ = try? await client.cancelCheckout(id: grant.id, sessionID: sessionID, profile: profile)
                        return .unavailable
                    }
                    return .proceed
                }
                return .unavailable
            }
        } catch CheckoutError.walletItemStale {
            return .stale
        } catch {
            return .unavailable
        }
    }

    private static let zeroDecimalCurrencies: Set<String> = [
        "BIF", "CLP", "DJF", "GNF", "ISK", "JPY", "KMF", "KRW", "PYG",
        "RWF", "UGX", "VND", "VUV", "XAF", "XOF", "XPF"
    ]

    /// Verify that the purchase review shown to the user matches the host grant's
    /// binding execution parameters (state, merchant origin, exact amount & currency,
    /// saved card brand/last-four, and shipping destination) before spending the grant.
    /// Freeform summary wording (items/delivery/terms prose) only needs to be non-empty
    /// and reference the approved destination so harmless model phrasing never blocks approval.
    static func reviewMatchesGrant(_ values: [String], grant: CheckoutGrant,
                                   pins: [WalletKind: WalletItemPin] = [:],
                                   allowedStates: Set<String> = ["pending"]) -> Bool {
        guard values.count == 6, allowedStates.contains(grant.state), grant.totalCents > 0 else { return false }
        let normItems = normalizeReviewText(values[1])
        let normDelivery = normalizeReviewText(values[2])
        let normTerms = normalizeReviewText(values[4])
        let normAddrLabel = normalizeReviewText(grant.addressLabel)
        guard !normItems.isEmpty, !normDelivery.isEmpty, !normTerms.isEmpty,
              !grant.cardID.isEmpty, !grant.addressID.isEmpty, !normAddrLabel.isEmpty,
              containsTokenSequence(normAddrLabel, in: normDelivery),
              !grant.cardVersion.isEmpty, !grant.addressVersion.isEmpty,
              pins.allSatisfy({ kind, pin in
                  switch kind {
                  case .card: pin.id == grant.cardID && pin.version == grant.cardVersion
                  case .address: pin.id == grant.addressID && pin.version == grant.addressVersion
                  }
              }) else { return false }
        guard let shownHost = merchantHostPort(values[0]),
              let grantHost = originHostPort(grant.merchantOrigin),
              shownHost == grantHost else { return false }
        guard let total = parseReviewTotal(values[5]),
              total.currency == grant.currency.uppercased(),
              total.minorUnits == grant.totalCents else { return false }
        let normPayment = normalizeReviewText(values[3])
        let normSummary = normalizeReviewText(grant.cardSummary)
        let normLabeled = normalizeReviewText(grant.cardLabel) + normSummary
        return normPayment == normSummary || normPayment == normLabeled
    }

    private static func normalizeReviewText(_ raw: String) -> [String] {
        let unified = raw.lowercased().replacingOccurrences(of: "×", with: " x ")
        var tokens: [String] = []
        var current = ""
        for scalar in unified.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func containsTokenSequence(_ needle: [String], in haystack: [String]) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else { return false }
        for start in 0...(haystack.count - needle.count) {
            if Array(haystack[start..<(start + needle.count)]) == needle { return true }
        }
        return false
    }

    private static func merchantHostPort(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let hostText: String
        if trimmed.hasSuffix(")"), let open = trimmed.lastIndex(of: "(") {
            hostText = String(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)])
        } else {
            hostText = trimmed
        }
        let parts = hostText.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 2 else { return nil }
        let host = String(parts[0]).lowercased()
        guard !host.isEmpty else { return nil }
        if parts.count == 2 {
            guard let port = Int(parts[1]), (1...65535).contains(port) else { return nil }
            return port == 443 ? host : "\(host):\(port)"
        }
        return host
    }

    private static func originHostPort(_ raw: String) -> String? {
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        if let port = url.port, port != 443 {
            return "\(host):\(port)"
        }
        return host
    }

    private static func parseReviewTotal(_ raw: String) -> (currency: String, minorUnits: Int)? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 32 else { return nil }
        let code: String
        let rest: String
        if text.hasPrefix("$") {
            code = "USD"
            rest = String(text.dropFirst())
        } else {
            guard let space = text.firstIndex(of: " ") else { return nil }
            let prefix = String(text[..<space])
            guard prefix.count == 3,
                  prefix.unicodeScalars.allSatisfy({ ("A"..."Z").contains(Character($0)) }) else { return nil }
            code = prefix
            rest = String(text[text.index(after: space)...])
        }
        guard let match = rest.wholeMatch(of: /([0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(?:\.([0-9]{2}))?/) else {
            return nil
        }
        let digits = String(match.1).replacingOccurrences(of: ",", with: "")
        guard digits.count <= 7, let whole = Int(digits) else { return nil }
        if let fraction = match.2 {
            guard !zeroDecimalCurrencies.contains(code), let frac = Int(fraction) else { return nil }
            let total = whole * 100 + frac
            return total > 0 ? (code, total) : nil
        }
        guard zeroDecimalCurrencies.contains(code), whole > 0 else { return nil }
        return (code, whole)
    }

}

/// No label, card fields or address text is sent in a turn, even a hidden one.
struct WalletChoice: Codable, Equatable {
    let kind: String
    let id: String
    let revision: String
    /// The pinned item version, when the wallet supplies one. Older messages
    /// and unversioned wallets leave it out.
    let version: String?

    init(item: WalletItem, revision: String) {
        kind = item.kind.rawValue
        id = item.id
        self.revision = revision
        version = item.version.isEmpty ? nil : item.version
    }

    static func parse(_ text: String) -> WalletChoice? {
        let lines = text.split(separator: "\n", maxSplits: 2)
        guard lines.count == 3, lines[0].hasPrefix("Hermie checkout change "), lines[1].utf8.count <= 512,
              let choice = try? JSONDecoder().decode(Self.self, from: Data(lines[1].utf8)),
              WalletKind(rawValue: choice.kind) != nil, !choice.id.isEmpty, !choice.revision.isEmpty else { return nil }
        return choice
    }

    func message(for order: ReplyActions.Proposal? = nil) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = String(decoding: try! encoder.encode(self), as: UTF8.self)
        let review = order.map {
            if let previous = RosterModel.checkoutGrant(of: $0.key) {
                return "Recheck checkout. Call hermie_wallet propose with supersedes_id=\(previous). Show a fresh ::purchase using the new proposal.id and updated shipping, fees, timing and total."
            }
            return "Recheck the existing checkout and give me a fresh ::purchase{id=\($0.key.dropFirst("purchase:".count))} review with the updated shipping, fees, timing and total."
        } ?? "Resume the pending task if there is one. Show a purchase review when ready."
        return """
        Hermie checkout change \(order?.reference ?? "selection")
        \(data)
        Use this saved \(kind == "card" ? "payment method" : "shipping address") for this task only. Keep the other choice unchanged. Look up the exact reference with hermie_wallet. Stop if unavailable, stale or ambiguous. Never substitute, reveal private fields or ask for them in chat. \(review) No purchase or submission is authorized.
        """
    }
}
