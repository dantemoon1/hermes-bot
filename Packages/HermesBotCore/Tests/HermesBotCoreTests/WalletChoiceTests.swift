import Foundation
import HermesBotUI
import HermesKit
import Network
import Testing
@testable import HermesBotCore

@MainActor struct WalletChoiceTests {
    private let office = WalletItem(id: "office", kind: .address, label: "Private label",
                                    summary: "Private city", isDefault: false)
    private let order = """
    ::purchase{id=book}
    Merchant | Items | Delivery | Payment | Terms | Total
    --- | --- | --- | --- | --- | ---
    field.example | 1 book | Home | Visa 4242 | Tax included | USD 19.33
    """

    @Test func walletMarkersOnlyOfferNativeNavigation() {
        for kind in WalletKind.allCases {
            let line = "::wallet{kind=\(kind.rawValue)}"
            #expect(ChatModel.style(reply: "Choose\n" + line).last?.kind == .wallet(kind))
            #expect(ReplyFormat.copyText("Choose\n" + line) == "Choose")
            #expect(ReplyFormat.blocks(of: "```\n" + line + "\n```").first?.kind == .code)
        }
        for text in ["::wallet{}", "::wallet{kind=card id=1}", "::wallet{kind=money}", "::wallet{kind=address url=site}"] {
            #expect(!ReplyFormat.blocks(of: text).contains { if case .wallet = $0.kind { true } else { false } })
        }
    }

    @Test func choiceCarriesAVersionOnlyWhenTheWalletHasOne() throws {
        let versioned = WalletItem(id: "office", kind: .address, label: "Office",
                                   summary: "Evanston", isDefault: false, version: "aaaabbbbccccdddd")
        let choice = WalletChoice(item: versioned, revision: "rev-one")
        #expect(choice.version == "aaaabbbbccccdddd")
        let message = choice.message()
        #expect(message.contains(#""version":"aaaabbbbccccdddd""#))
        #expect(WalletChoice.parse(message)?.version == "aaaabbbbccccdddd")
        #expect(WalletChoice.parse(message)?.id == "office")

        let plain = WalletChoice(item: WalletItem(id: "home", kind: .address, label: "Home",
                                                  summary: "Chicago", isDefault: true),
                                 revision: "rev-one")
        #expect(plain.version == nil)
        #expect(!plain.message().contains("version"))

        // A legacy turn has no version key at all and still decodes.
        let legacy = """
        Hermie checkout change 012345abcdef
        {"kind":"address","id":"home","revision":"rev-one"}
        Use this saved shipping address for this task only.
        """
        #expect(WalletChoice.parse(legacy)?.version == nil)
        #expect(WalletChoice.parse(legacy)?.revision == "rev-one")
    }

    @Test func eachChangePinsOnlyItsOwnKindAndKeepsTheOther() throws {
        let state = ReplyActions()
        let first = TranscriptItem.bot(id: 1, text: order)
        let office = TranscriptItem.bot(id: 3, text: "")
        let card = TranscriptItem.bot(id: 5, text: "")
        let legacy = TranscriptItem.bot(id: 7, text: "")
        let officeText = order.replacingOccurrences(of: "Home", with: "Office")
        let cardText = officeText.replacingOccurrences(of: "Visa 4242", with: "Mastercard 1234")
            .replacingOccurrences(of: "19.33", with: "19.24")
        let homeText = cardText.replacingOccurrences(of: "Office", with: "Home")
        let styled = [first.id: ChatModel.style(reply: order), office.id: ChatModel.style(reply: officeText),
                      card.id: ChatModel.style(reply: cardText), legacy.id: ChatModel.style(reply: homeText)]
        state.reconcile([first], styled: styled)
        guard case .ready(let original) = state.state(first.id, block: 0) else {
            Issue.record("No review"); return
        }
        #expect(state.expectedItemVersions(for: original).isEmpty)

        let officeItem = WalletItem(id: "office", kind: .address, label: "Office",
                                    summary: "Evanston", isDefault: false, version: "aaaa1111bbbb2222")
        var messages: [ChatMessage] = [
            .init(id: 1, role: "assistant", text: order),
            .init(id: 2, role: "user", text: WalletChoice(item: officeItem, revision: "rev-two").message(for: original),
                  displayKind: "hidden"),
            .init(id: 3, role: "assistant", text: officeText)
        ]
        state.reconcile([office], styled: styled, messages: messages)
        guard case .ready(let shipping) = state.state(office.id, block: 0) else {
            Issue.record("No shipping revision"); return
        }
        #expect(state.expectedItemVersions(for: shipping)
                == [.address: WalletItemPin(id: "office", version: "aaaa1111bbbb2222")])
        #expect(state.expectedRevision(for: shipping) == "rev-two")

        let cardItem = WalletItem(id: "mastercard", kind: .card, label: "Work",
                                  summary: "Mastercard 1234", isDefault: false, version: "cccc3333dddd4444")
        messages += [
            .init(id: 4, role: "user",
                  text: WalletChoice(item: cardItem, revision: "rev-three").message(for: shipping),
                  displayKind: "hidden"),
            .init(id: 5, role: "assistant", text: cardText)
        ]
        state.reconcile([office, card], styled: styled, messages: messages)
        guard case .ready(let payment) = state.state(card.id, block: 0) else {
            Issue.record("No payment revision"); return
        }
        // The card change must not drop the address pin captured earlier.
        #expect(state.expectedItemVersions(for: payment) == [
            .address: WalletItemPin(id: "office", version: "aaaa1111bbbb2222"),
            .card: WalletItemPin(id: "mastercard", version: "cccc3333dddd4444")
        ])
        #expect(state.expectedRevision(for: payment) == "rev-three")

        // A change from an unversioned wallet drops only its own pin.
        let legacyChoice = """
        Hermie checkout change \(payment.reference)
        {"kind":"address","id":"home","revision":"rev-four"}
        Use this saved shipping address for this task only.
        """
        messages += [.init(id: 6, role: "user", text: legacyChoice, displayKind: "hidden"),
                     .init(id: 7, role: "assistant", text: homeText)]
        state.reconcile([office, card, legacy], styled: styled, messages: messages)
        guard case .ready(let updated) = state.state(legacy.id, block: 0) else {
            Issue.record("No legacy revision"); return
        }
        #expect(state.expectedItemVersions(for: updated)
                == [.card: WalletItemPin(id: "mastercard", version: "cccc3333dddd4444")])
        #expect(state.expectedRevision(for: updated) == "rev-four")
    }

    @Test func changingShippingRetiresOldPriceAcrossReloadWithoutAuthorizing() throws {
        let state = ReplyActions()
        let first = TranscriptItem.bot(id: 1, text: order)
        let updated = order.replacingOccurrences(of: "Home", with: "Office").replacingOccurrences(of: "19.33", with: "19.24")
        let later = TranscriptItem.bot(id: 3, text: updated)
        let styled = [first.id: ChatModel.style(reply: order), later.id: ChatModel.style(reply: updated)]
        state.reconcile([first], styled: styled)
        guard case .ready(let old) = state.state(first.id, block: 0) else { Issue.record("No review"); return }
        let change = WalletChoice(item: office, revision: "1").message(for: old)
        #expect(!change.contains("Private"))
        #expect(change.contains("::purchase{id=book}"))
        #expect(ActionOutcome.identifier(change) == nil)
        #expect(change.contains("No purchase or submission is authorized"))
        var messages: [ChatMessage] = [.init(id: 1, role: "assistant", text: order),
                                       .init(id: 2, role: "user", text: change, displayKind: "hidden")]
        let reopened = ReplyActions()
        reopened.reconcile([first], styled: styled, messages: messages)
        reopened.visibility(first.id, block: 0, visible: true)
        #expect(!reopened.canSubmit(old))
        #expect(reopened.state(first.id, block: 0) == .earlier)
        messages.append(.init(id: 3, role: "assistant", text: updated))
        reopened.reconcile([first, later], styled: styled, messages: messages)
        guard case .ready(let fresh) = reopened.state(later.id, block: 0) else { Issue.record("No new review"); return }
        #expect(fresh.values[2] == "Office")
        #expect(fresh.values[3] == "Visa 4242")
        #expect(fresh.values[5] == "USD 19.24")
        #expect(fresh.reference != old.reference)
        #expect(reopened.expectedRevision(for: fresh) == "1")
        var displayed: [TranscriptItem] = [first, .activity(id: 8, tools: ["checkout"]), later]
        reopened.collapseWalletRevisions(&displayed, styled: styled)
        #expect(displayed == [later])
        var conversation: [TranscriptItem] = [first, .user(id: 9, text: "Change it"), later]
        reopened.collapseWalletRevisions(&conversation, styled: styled)
        #expect(conversation.count == 3)
        #expect(!reopened.canSubmit(old))
    }

    // MARK: Place order

    private let grant = "7f0d1e62-0a4b-4c9d-9e6a-3f6d2b1c0a55"

    private func review(_ key: String) -> ReplyActions.Proposal {
        ReplyActions.Proposal(format: .purchase,
                              values: ["field.example", "1 book", "Home · Tomorrow", "Visa 4242", "Tax included", "USD 19.24"],
                              key: key, origin: "1/0")
    }

    @Test func onlyAReviewPinnedToAHostGrantCanAuthorizeOne() {
        let roster = RosterModel(readsEnvironment: false)
        #expect(roster.walletAccess(order: review("purchase:" + grant)).authorize != nil)
        // An older review names no grant: it keeps the wallet-revision check it always had,
        // and the same is true of anything that is not a purchase.
        for key in ["purchase:book", "purchase:not-a-uuid", "purchase:", "email:" + grant] {
            #expect(roster.walletAccess(order: review(key)).authorize == nil, "\(key)")
        }
        #expect(roster.walletAccess().authorize == nil)
        #expect(roster.walletAccess(prompt: "item/0").authorize == nil)
    }

    @Test func aGrantedOrderIsSpentOnTheHostBeforeAnythingIsSent() async throws {
        let (host, endpoint) = try await CheckoutHost.start()
        defer { host.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()

        let outcome = await RosterModel.authorizeHostGrant(
            grant, review: review("purchase:" + grant).values, profile: "default", sessionID: "chat-main", valid: { true }
        ) { client }
        #expect(outcome == .proceed)
        // The grant is read afresh, verified against the shown review, then spent with its digest.
        #expect(host.actions == ["get", "authorize"])
        #expect(host.params(at: 0)["id"] as? String == grant)
        #expect(host.params(at: 0)["profile"] as? String == "default")
        #expect(host.params(at: 1)["id"] as? String == grant)
        #expect(host.params(at: 1)["digest"] as? String == CheckoutHost.digest)
        await client.disconnect()
    }

    @Test func mismatchedReviewDetailsRefuseAuthorizationWithoutSpendingGrant() async throws {
        let (host, endpoint) = try await CheckoutHost.start(totalCents: 19240)
        defer { host.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()

        // Shown USD 19.24 vs host grant USD 192.40 -> stale, NEVER calls authorize!
        let higher = await RosterModel.authorizeHostGrant(
            grant, review: review("purchase:" + grant).values, profile: "default", sessionID: "chat-main", valid: { true }
        ) { client }
        #expect(higher == .stale)
        #expect(host.actions == ["get"])
        await client.disconnect()

        let base = CheckoutGrant(
            id: grant, merchantOrigin: "https://field.example", items: "1 book",
            delivery: "Home · Tomorrow", terms: "Tax included",
            cardID: "visa", cardVersion: "card-v1", cardLabel: "Personal", cardSummary: "Visa 4242",
            addressID: "home", addressVersion: "address-v1", addressLabel: "Home",
            totalCents: 1924, currency: "USD", totalDisplay: "USD 19.24",
            digest: CheckoutHost.digest, state: "pending", expiresAt: 1766000000.5
        )
        // Matching variations (brand-qualified merchant, $ shorthand for USD, masked/labeled card,
        // harmless prose paraphrasing of items/delivery/terms while keeping the binding destination)
        #expect(RosterModel.reviewMatchesGrant(
            ["Field Books (field.example)", "1 × Book (paperback)", "Ship to Home, arrives Tue",
             "Personal · Visa •••• 4242", "Standard shipping · Tax included", "$19.24"],
            grant: base
        ))
        let shown = review("purchase:" + grant).values
        #expect(!RosterModel.reviewMatchesGrant(shown, grant: base, pins: [.card: .init(id: "other", version: "card-v1")]))
        #expect(!RosterModel.reviewMatchesGrant(shown, grant: base, pins: [.address: .init(id: "home", version: "older")]))
        // Empty summary fields are still rejected
        for index in [1, 2, 4] {
            var blank = shown
            blank[index] = "   "
            #expect(!RosterModel.reviewMatchesGrant(blank, grant: base))
        }
        // Mismatches on amount, currency, merchant, payment, or destination address are all rejected
        for bad in [
            ["field.example", "1 book", "Home", "Visa 4242", "Tax included", "USD 19.23"],
            ["field.example", "1 book", "Home", "Visa 4242", "Tax included", "EUR 19.24"],
            ["other.example", "1 book", "Home", "Visa 4242", "Tax included", "USD 19.24"],
            ["field.example:8443", "1 book", "Home", "Visa 4242", "Tax included", "USD 19.24"],
            ["field.example", "1 book", "Home", "Mastercard 4444", "Tax included", "USD 19.24"],
            ["field.example", "1 book", "Office", "Visa 4242", "Tax included", "USD 19.24"],
            ["field.example", "1 book", "Hometown", "Visa 4242", "Tax included", "USD 19.24"],
        ] {
            #expect(!RosterModel.reviewMatchesGrant(bad, grant: base), "\(bad)")
        }
    }

    @Test func lostAuthorizeResponseReconcilesAndResumesUnspentGrant() async throws {
        // Host commits authorizeCheckout then drops the RPC response (returns an RPC error).
        // authorizeHostGrant reconciles via a read-only get and proceeds without orphaning the grant.
        let (host, endpoint) = try await CheckoutHost.start(failAuthorizeAfterCommit: true)
        defer { host.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()

        let outcome = await RosterModel.authorizeHostGrant(
            grant, review: review("purchase:" + grant).values, profile: "default", sessionID: "chat-main", valid: { true }
        ) { client }
        #expect(outcome == .proceed)
        #expect(host.actions == ["get", "authorize", "get"])

        // Retrying when the host already holds an unspent matching "authorized" grant also proceeds cleanly.
        let retry = await RosterModel.authorizeHostGrant(
            grant, review: review("purchase:" + grant).values, profile: "default", sessionID: "chat-main", valid: { true }
        ) { client }
        #expect(retry == .proceed)
        #expect(host.actions == ["get", "authorize", "get", "get"])
        await client.disconnect()
    }

    @Test func lostAuthorizeResponseAfterLeavingChatCancelsOrphanedGrant() async throws {
        let (host, endpoint) = try await CheckoutHost.start(failAuthorizeAfterCommit: true)
        defer { host.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()

        let outcome = await RosterModel.authorizeHostGrant(
            grant, review: review("purchase:" + grant).values, profile: "default", sessionID: "chat-main",
            valid: { !host.actions.contains("authorize") }
        ) { client }
        #expect(outcome == .unavailable)
        #expect(host.actions == ["get", "authorize", "get", "cancel"])
        await client.disconnect()
    }

    @Test func lostDestinationAfterAuthorizationRevokesTheUnconsumedGrant() async throws {
        let (host, endpoint) = try await CheckoutHost.start()
        defer { host.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        let result = await RosterModel.authorizeHostGrant(
            grant, review: review("purchase:" + grant).values, profile: "default", sessionID: "chat-main",
            valid: { !host.actions.contains("authorize") }
        ) { client }
        #expect(result == .unavailable)
        #expect(host.actions == ["get", "authorize", "cancel"])
        #expect(host.params(at: 2)["session_id"] as? String == "chat-main")
        await client.disconnect()
    }

    @Test func replacingAGrantRequestsANewUUID() {
        let choice = WalletChoice(item: .init(id: "home", kind: .address, label: "Home", summary: "Chicago",
                                               isDefault: true, version: "123456789abcdef0"), revision: "revision")
        let message = choice.message(for: review("purchase:" + grant))
        #expect(message.contains("supersedes_id=" + grant))
        #expect(!message.contains("::purchase{id=" + grant))
    }

    @Test func leavingDuringGrantReadCannotAuthorize() async throws {
        let (host, endpoint) = try await CheckoutHost.start()
        defer { host.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        let result = await RosterModel.authorizeHostGrant(
            grant, review: review("purchase:" + grant).values, profile: "default", sessionID: "chat-main",
            valid: { host.actions.isEmpty }
        ) { client }
        #expect(result == .unavailable)
        #expect(host.actions == ["get"])
        #expect(host.params(at: 0)["session_id"] as? String == "chat-main")
        await client.disconnect()
    }

    @Test func changedItemsStaleTheOrderAndNothingIsSent() async throws {
        let (host, endpoint) = try await CheckoutHost.start(stale: true)
        defer { host.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        let outcome = await RosterModel.authorizeHostGrant(
            grant, review: review("purchase:" + grant).values, profile: "default", sessionID: "chat-main", valid: { true }
        ) { client }
        #expect(outcome == .stale)
        #expect(host.actions == ["get", "authorize"])
        await client.disconnect()
    }

    @Test func anOrderIsNeverAuthorizedWithoutAClientOrAChatToReturnTo() async throws {
        let (host, endpoint) = try await CheckoutHost.start()
        defer { host.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        #expect(await RosterModel.authorizeHostGrant(
            grant, review: review("purchase:" + grant).values, profile: "default", sessionID: "chat-main", valid: { false }
        ) { client } == .unavailable)
        #expect(await RosterModel.authorizeHostGrant(
            grant, review: review("purchase:" + grant).values, profile: "default", sessionID: "chat-main", valid: { true }
        ) { nil } == .unavailable)
        // Nothing was asked of the host for either.
        #expect(host.actions.isEmpty)
        await client.disconnect()
    }

    // MARK: A checkout security code

    @Test func aSecurityCodeLineSaysOnlyThatItWent() {
        let question = BotQuestion(id: "c", sessionID: "s", route: .request(.string("c")),
                                   kind: .checkoutCVC(origin: "https://field.example", label: "Personal",
                                                      summary: "Visa 4242"))
        let entered = ChatQuestions.ending(for: question, .value("847"))
        #expect(entered.mark == .allowed)
        #expect(entered.text == "Security code entered")
        #expect(entered.detail == "Personal · Visa 4242")

        let cancelled = ChatQuestions.ending(for: question, .value(""))
        #expect(cancelled.mark == .denied)
        #expect(cancelled.text == "Security code cancelled")
        #expect(cancelled.detail == "Personal · Visa 4242")

        let skipped = ChatQuestions.ending(for: question, .skipped)
        #expect(skipped.mark == .denied)
        #expect(skipped.text == "Security code cancelled")

        let timedOut = ChatQuestions.ending(endedBy: "timeout", question)
        #expect(timedOut.mark == .timedOut)
        #expect(timedOut.text == "Security code timed out")
        #expect(timedOut.detail == "Personal · Visa 4242")

        // The code itself is nowhere in the line that stays, however it is read.
        for ending in [entered, cancelled, skipped, timedOut] {
            #expect(!ending.text.contains("847"))
            #expect(!(ending.detail ?? "").contains("847"))
            #expect(!String(describing: ending).contains("847"))
            #expect(!String(reflecting: ending).contains("847"))
        }
    }

    // MARK: A browser vault login and code

    @Test func aVaultLoginLineSaysOnlyThatItWasSaved() throws {
        let question = BotQuestion(id: "v", sessionID: "s", route: .request(.string("v")),
                                   kind: .vaultSaveLogin(origin: "https://field.example", site: "Field"))
        #expect(RosterModel.waitingText(for: question.kind) == "Waiting for sign-in")

        let credentials = try #require(VaultLoginCredentials(identifier: "me@example.com", password: "hunter2"))
        let saved = ChatQuestions.ending(for: question, .vaultSaveLogin(credentials))
        #expect(saved.mark == .allowed)
        #expect(saved.text == "Login saved")
        #expect(saved.detail == "Field")

        let skipped = ChatQuestions.ending(for: question, .vaultSaveLogin(nil))
        #expect(skipped.mark == .denied)
        #expect(skipped.text == "Skipped login")
        #expect(skipped.detail == "Field")

        // A cancel that comes as a plain skip says the same.
        #expect(ChatQuestions.ending(for: question, .skipped).text == "Skipped login")

        let timedOut = ChatQuestions.ending(endedBy: "timeout", question)
        #expect(timedOut.mark == .timedOut)
        #expect(timedOut.text == "Login request timed out")
        #expect(timedOut.detail == "Field")

        // The login itself is nowhere in the line that stays, however it is read.
        for ending in [saved, skipped, timedOut, ChatQuestions.ending(endedBy: "resolved", question)] {
            let readings = [ending.text, ending.detail ?? "", ending.quote ?? "",
                            String(describing: ending), String(reflecting: ending)]
            for reading in readings {
                for secret in ["hunter2", "me@example.com"] {
                    #expect(!reading.contains(secret), "\(secret) showed in \(reading)")
                }
            }
        }
        #expect(ChatQuestions.detail(of: question) == "Field")
    }

    @Test func aVaultCodeLineSaysOnlyThatItWent() {
        let question = BotQuestion(id: "v", sessionID: "s", route: .request(.string("v")),
                                   kind: .vaultCode(site: "Field", hint: "Sent by SMS to +1 555 0100"))
        #expect(RosterModel.waitingText(for: question.kind) == "Waiting for a verification code")

        let entered = ChatQuestions.ending(for: question, .vaultCode("482910"))
        #expect(entered.mark == .allowed)
        #expect(entered.text == "Verification code entered")
        #expect(entered.detail == "Field")

        for answer in [QuestionAnswer.vaultCode(nil), .vaultCode(""), .skipped] {
            let ending = ChatQuestions.ending(for: question, answer)
            #expect(ending.mark == .denied, "\(answer)")
            #expect(ending.text == "Skipped verification code", "\(answer)")
            #expect(ending.detail == "Field")
        }

        let timedOut = ChatQuestions.ending(endedBy: "timeout", question)
        #expect(timedOut.mark == .timedOut)
        #expect(timedOut.text == "Verification code timed out")
        #expect(timedOut.detail == "Field")

        // The code itself is nowhere in the line that stays, however it is read.
        for ending in [entered, timedOut, ChatQuestions.ending(endedBy: "resolved", question)] {
            let readings = [ending.text, ending.detail ?? "", ending.quote ?? "",
                            String(describing: ending), String(reflecting: ending)]
            for reading in readings {
                #expect(!reading.contains("482910"), "the code showed in \(reading)")
            }
        }
    }
}

/// A WebSocket server on localhost playing the checkout host, recording each action it saw.
private final class CheckoutHost: @unchecked Sendable {
    static let digest = String(repeating: "0123456789abcdef", count: 4)
    private static let method = "plugin.hermie-device.checkout"
    private static let greeting = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"session_authority":true}}}"#

    private let listener: NWListener
    private let queue = DispatchQueue(label: "CheckoutHost")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var received: [[String: Any]] = []
    private let stale: Bool
    private let totalCents: Int
    private let failAuthorizeAfterCommit: Bool
    private var state = "pending"

    private init(listener: NWListener, stale: Bool, totalCents: Int, failAuthorizeAfterCommit: Bool) {
        self.listener = listener
        self.stale = stale
        self.totalCents = totalCents
        self.failAuthorizeAfterCommit = failAuthorizeAfterCommit
    }

    static func start(stale: Bool = false, totalCents: Int = 1924,
                      failAuthorizeAfterCommit: Bool = false) async throws -> (CheckoutHost, GatewayEndpoint) {
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        let listener = try NWListener(using: parameters, on: .any)
        let host = CheckoutHost(listener: listener, stale: stale, totalCents: totalCents,
                                failAuthorizeAfterCommit: failAuthorizeAfterCommit)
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
            listener.newConnectionHandler = { connection in host.accept(connection) }
            listener.start(queue: host.queue)
        }
        return (host, GatewayEndpoint("127.0.0.1:\(port)")!)
    }

    /// The `action` of every checkout request seen, oldest first.
    var actions: [String] { lock.withLock { received.compactMap { $0["action"] as? String } } }

    func params(at index: Int) -> [String: Any] { lock.withLock { received[index] } }

    func stop() {
        listener.cancel()
        queue.async {
            for one in self.connections { one.cancel() }
            self.connections = []
        }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state else { return }
            self.send(Self.greeting, on: connection)
            self.receive(on: connection)
        }
        connection.start(queue: queue)
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil, let data,
                  let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = request["id"], let method = request["method"] as? String else { return }
            self.send(self.answer(id: id, method: method,
                                  params: request["params"] as? [String: Any] ?? [:]), on: connection)
            self.receive(on: connection)
        }
    }

    private func answer(id: Any, method: String, params: [String: Any]) -> String {
        guard method == Self.method else {
            return #"{"jsonrpc":"2.0","id":\#(id),"result":{}}"#
        }
        lock.withLock { received.append(params) }
        let action = params["action"] as? String ?? ""
        let grant = params["id"] as? String ?? ""
        let result: String
        if action == "authorize", stale {
            result = #"{"ok":false,"error":"wallet_item_stale"}"#
        } else if action == "authorize", failAuthorizeAfterCommit {
            lock.withLock { state = "authorized" }
            return #"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32000,"message":"simulated lost response"}}"#
        } else {
            let nextState: String = lock.withLock {
                if action == "authorize" { state = "authorized" }
                else if action == "cancel" { state = "cancelled" }
                return state
            }
            result = #"{"ok":true,"grant":\#(Self.grant(grant, state: nextState, totalCents: totalCents))}"#
        }
        return #"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#
    }

    /// The exact public shape from `PurchaseGrant.to_public_dict()`.
    private static func grant(_ id: String, state: String, totalCents: Int) -> String {
        let totalDisplay = String(format: "USD %.2f", Double(totalCents) / 100.0)
        return """
        {"id":"\(id)","merchant_origin":"https://field.example","items":"1 book",
         "delivery":"Home · Tomorrow","terms":"Tax included","card_id":"visa",
         "card_version":"card-v1","card_label":"Personal","card_summary":"Visa 4242",
         "address_id":"home","address_version":"address-v1","address_label":"Home",
         "total_cents":\(totalCents),"currency":"USD","total_display":"\(totalDisplay)","note":"",
         "digest":"\(digest)","state":"\(state)","expires_at":1766000000.5,
         "order_ref":"","evidence_url":"","reason":""}
        """
    }

    private func send(_ text: String, on connection: NWConnection) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        connection.send(content: Data(text.utf8), contentContext: context, completion: .idempotent)
    }
}
