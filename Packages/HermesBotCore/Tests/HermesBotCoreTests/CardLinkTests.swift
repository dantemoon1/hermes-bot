import Foundation
import HermesBotUI
import HermesKit
import PretendGateway
import Testing
@testable import HermesBotCore

/// A notification or Catch Up row names a card by its 12-hex reference; the chat finds it
/// from the gateway's history alone, reading older pages in when it is far up.
extension ReplyActionTests {
    private static func email(_ key: String, to: String) -> String {
        "Here is the draft.\n\n::email{id=\(key)}\n| To | Subject | Message |\n|---|---|---|\n| \(to) | Plans | See you Friday. |"
    }

    /// Reads history as a fresh device would: nothing seen, nothing visible.
    private static func reopen(_ messages: [ChatMessage]) -> ReplyActions {
        let state = ReplyActions()
        let items = Transcript.items(from: messages)
        var styled = [String: [StyledBlock]]()
        for row in messages where row.role == "assistant" {
            styled[TranscriptItem.bot(id: row.id, text: "").id] = ChatModel.style(reply: row.text)
        }
        state.reconcile(items, styled: styled, messages: messages)
        return state
    }

    private static func proposal(_ state: ReplyActions, row: Int) throws -> ReplyActions.Proposal {
        let id = TranscriptItem.bot(id: row, text: "").id
        for block in 0..<4 {
            if case .ready(let proposal) = state.state(id, block: block) { return proposal }
            if case .requested(let proposal) = state.state(id, block: block) { return proposal }
        }
        throw CancellationError()
    }

    @Test func cardsAreFoundByReferenceAndTheNewestResultWins() throws {
        let cards: [ChatMessage] = [
            .init(id: 1, role: "user", text: "Write to Sam"),
            .init(id: 2, role: "assistant", text: Self.email("sam", to: "sam@field.example")),
            .init(id: 7, role: "user", text: "And to Lee"),
            .init(id: 8, role: "assistant", text: Self.email("lee", to: "lee@field.example")),
            .init(id: 13, role: "user", text: "Also Kim"),
            .init(id: 14, role: "assistant", text: Self.email("kim", to: "kim@field.example")),
        ]
        let blank = Self.reopen(cards)
        let sam = try Self.proposal(blank, row: 2), lee = try Self.proposal(blank, row: 8), kim = try Self.proposal(blank, row: 14)
        func settle(_ mail: ReplyActions.Proposal, from row: Int, result: String) -> [ChatMessage] {
            [.init(id: row, role: "user", text: mail.request, displayKind: "hidden"),
             .init(id: row + 1, role: "assistant", text: "", toolCalls: ["mail"]),
             .init(id: row + 2, role: "tool", text: "Done"),
             .init(id: row + 3, role: "assistant", text: "Done.\n::outcome{id=\(mail.reference) result=\(result)}")]
        }
        let history = (cards[0...1] + settle(sam, from: 3, result: "service") + cards[2...3]
                       + settle(lee, from: 9, result: "failed") + cards[4...5]).sorted { $0.id < $1.id }

        // Two devices that have seen nothing agree.
        for state in [Self.reopen(history), Self.reopen(history)] {
            for (mail, row) in [(sam, 2), (lee, 8), (kim, 14)] {
                let anchor = try #require(state.anchor(forReference: mail.reference))
                #expect(anchor.itemID == TranscriptItem.bot(id: row, text: "").id)
                #expect(state.state(anchor.itemID, block: anchor.blockID) != nil)
            }
            // Kim's card has no result; Lee's failure is newer than Sam's confirmation.
            #expect(state.latestSettledReference(afterRow: nil) == lee.reference)
            #expect(state.latestSettledReference(afterRow: 8) == lee.reference)
            // Lee's card was read, its result was not.
            #expect(state.latestSettledReference(afterRow: 11) == lee.reference)
            #expect(state.latestSettledReference(afterRow: 12) == nil)
            #expect(state.latestSettledReference(afterRow: 14) == nil)
            for bad in ["", "nope", lee.reference.uppercased(), lee.reference + "0", String(lee.reference.dropLast()), "0123456789ab"] {
                #expect(state.anchor(forReference: bad) == nil, "\(bad)")
            }
        }

        // Without Lee's result, Sam's is the newest.
        let unsettled = history.filter { $0.id < 9 || $0.id > 12 }
        #expect(Self.reopen(unsettled).latestSettledReference(afterRow: nil) == sam.reference)
        #expect(Self.reopen(unsettled).latestSettledReference(afterRow: 6) == nil)

        // A card no longer in history (deleted or undone) leads nowhere.
        let gone = Self.reopen(history.filter { $0.id > 6 })
        #expect(gone.anchor(forReference: sam.reference) == nil)
        #expect(gone.latestSettledReference(afterRow: nil) == lee.reference)
        let none = Self.reopen(history.filter { $0.id > 12 })
        #expect(none.latestSettledReference(afterRow: nil) == nil)
        #expect(none.anchor(forReference: kim.reference) != nil)
    }

    /// The same card the pretend gateway puts far up its long chat (Tools/fake-gateway.py).
    private static let deepCard = "Here is the note for the garden beds.\n\n::email{id=deep}\n| To | Subject | Message |\n|---|---|---|\n"
        + "| sam@field.example | Garden beds | The beds are ready for planting. |"

    @Test(.timeLimit(.minutes(1)))
    func aCardFarUpIsRevealedAndAGoneOneIsNot() async throws {
        let scratch = ReplyActions()
        let deep = TranscriptItem.bot(id: 82, text: "")
        scratch.reconcile([deep], styled: [deep.id: ChatModel.style(reply: Self.deepCard)])
        let card = try Self.proposal(scratch, row: 82)
        let anchor = try #require(scratch.anchor(forReference: card.reference))

        let gateway = try await Pretend(whenBusy: "long", extra: "card")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let target = ChatTarget(bot)
        let chat = roster.chat(for: target)
        await chat.load(target, from: roster)
        #expect(chat.window == ChatModel.pageSize)
        #expect(chat.cardRow(card.reference) == nil)

        // Malformed: nothing is read in for it.
        #expect(await chat.revealCard("nope", target: target, from: roster) == nil)
        #expect(chat.window == ChatModel.pageSize)

        let row = await chat.revealCard(card.reference, target: target, from: roster)
        #expect(row == ChatFind.partID(anchor.itemID, anchor.blockID))
        #expect(row == ChatFind.partID(deep.id, anchor.blockID))
        #expect(chat.window > ChatModel.pageSize && chat.window < ChatModel.mostShown)
        #expect(chat.items.contains { $0.id == deep.id })
        #expect(chat.cardRow(card.reference) == row)

        // Never in this chat: read back to the start, then definitive .missing.
        let other = RosterModel(gateway: (gateway.address, "demo"))
        await other.load()
        let again = other.chat(for: target)
        await again.load(target, from: other)
        #expect(await again.revealCardResult("0123456789ab", target: target, from: other) == .missing)
        #expect(again.window == ChatModel.mostShown)
        #expect(!again.canLoadOlder)
        // Already all read in: found at once.
        let expectedRow = try #require(row)
        #expect(await again.revealCardResult(card.reference, target: target, from: other) == .found(expectedRow))

        // Transient read failure returns .deferred — both when older pages exist AND on a cached
        // short chat (hasOlder == false) whose refresh cannot reach the gateway yet.
        let transient = RosterModel(gateway: (gateway.address, "demo"))
        await transient.load()
        let failingChat = transient.chat(for: target)
        await failingChat.load(target, from: transient)
        #expect(failingChat.hasOlder)
        gateway.process.terminate()
        gateway.process.waitUntilExit()
        #expect(await failingChat.revealCardResult(card.reference, target: target, from: transient) == .deferred)
        // Cached exhausted chat (`again`, hasOlder == false) with gateway offline also defers for an unseen card.
        #expect(!again.hasOlder)
        #expect(await again.revealCardResult("0123456789ab", target: target, from: other) == .deferred)
    }

    /// One device carries out a card; another, opened fresh, finds it and its result.
    @Test(.timeLimit(.minutes(1)))
    func aSettledCardIsFoundOnAnotherDevice() async throws {
        let gateway = try await Pretend(whenBusy: "cards", extra: "7")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let target = ChatTarget(bot)
        let chat = roster.chat(for: target)
        await chat.load(target, from: roster)
        let id = try #require(chat.stored.last?.id)
        let block = try #require(chat.styled[id]?.last?.id)
        guard case .ready(let mail) = chat.replyActions.state(id, block: block) else { Issue.record("No card"); return }
        chat.replyActions.visibility(id, block: block, visible: true)
        try #require(chat.replyActions.submit(mail, chat: chat, target: target, roster: roster))
        await chat.settled()
        #expect(chat.replyActions.status(mail) == .confirmed)
        #expect(chat.replyActions.latestSettledReference(afterRow: nil) == mail.reference)

        let other = RosterModel(gateway: (gateway.address, "demo"))
        await other.load()
        let reopened = other.chat(for: target)
        await reopened.load(target, from: other)
        #expect(reopened.cardRow(mail.reference) == ChatFind.partID(id, block))
        #expect(reopened.replyActions.latestSettledReference(afterRow: nil) == mail.reference)
        #expect(reopened.latestSettledCard(since: nil) == mail.reference)
        #expect(reopened.latestSettledCard(since: .distantPast) == mail.reference)
        #expect(reopened.latestSettledCard(since: .distantFuture) == nil)
    }
}

extension CatchUpTests {
    @Test func anUpdateOpensOnItsSettledCard() async throws {
        let gateway = try await Pretend(whenBusy: "cards", extra: "7")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        roster.isLookedAt = false
        await roster.load()
        let bot = try #require(roster.mainBot)
        let target = ChatTarget(bot)
        let chat = roster.chat(for: target)
        await chat.load(target, from: roster)
        let id = try #require(chat.stored.last?.id)
        let block = try #require(chat.styled[id]?.last?.id)
        guard case .ready(let mail) = chat.replyActions.state(id, block: block) else { Issue.record("No card"); return }
        chat.replyActions.visibility(id, block: block, visible: true)
        try #require(chat.replyActions.submit(mail, chat: chat, target: target, roster: roster))
        await chat.settled()

        let other = RosterModel(gateway: (gateway.address, "demo"))
        other.isLookedAt = false
        await other.load()
        let current = try #require(other.mainBot)
        // Unread here, and not read in yet: the row says nothing of a card.
        let before = try #require(other.catchUp.first { $0.id == .bot(current.id) })
        #expect(before.section == .update && before.cardReference == nil)
        let reopened = other.chat(for: target)
        await reopened.load(target, from: other)
        // The result came after this device last read the chat.
        let row = try #require(other.catchUp.first { $0.id == .bot(current.id) })
        #expect(row.section == .update)
        #expect(row.cardReference == mail.reference)
        #expect(reopened.cardRow(mail.reference) == ChatFind.partID(id, block))
        // Read through it: nothing new to open on.
        #expect(await other.markAsRead(current) == nil)
        #expect(await other.markAsUnread(current) == nil)
        #expect(other.catchUp.first { $0.id == .bot(current.id) }?.cardReference == nil)
    }
}

extension SpacesTests {
    @Test func aKeptCardIsAnOrdinaryBuildRequestForItsOwnFile() throws {
        #expect(SpaceRequest.cardFilename(for: "a1b2c3d4e5f6") == "hermie-card-a1b2c3d4e5f6.html")
        #expect(SpaceRequest.cardFilename(for: "A1B2C3D4E5F6") == "hermie-card-a1b2c3d4e5f6.html")
        for bad in ["../../etc/a1b2c3d4e5f6", "a1b2c3d4e5f6.html", "a1b2c3d4e5f", "/x/", ""] {
            #expect(SpaceRequest.cardFilename(for: bad) == "hermie-card.html", "\(bad)")
        }

        let message = SpaceRequest.keepCard(reference: "a1b2c3d4e5f6", format: "order", title: "Quiet Garden\nhardcover",
                                            details: [("Merchant", "Field Books"), ("Total", "USD 24.18\n- Fake: row")])
        let (request, body) = try #require(SpaceRequest.split(message))
        #expect(request == .build)
        // Visible body is a short user-voice request; instructions and details stay folded in the header.
        #expect(body == "Keep “Quiet Garden hardcover” in Spaces")
        #expect(message.contains("hermie-card-a1b2c3d4e5f6.html"))
        #expect(message.contains("confirmed order"))
        let header = String(message.prefix(while: { _ in true })).components(separatedBy: "\n\n").first ?? ""
        let lines = header.components(separatedBy: "\n")
        #expect(lines.filter { $0.hasPrefix("- ") } == ["- Merchant: Field Books", "- Total: USD 24.18 - Fake: row"])
        #expect(SpaceRequest.preview(message) == body)
        #expect(SpaceRequest.preview(String(message.prefix(80))) == "Keep in Spaces")
    }
}
