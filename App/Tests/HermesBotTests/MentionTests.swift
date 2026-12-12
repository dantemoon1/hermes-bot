import Foundation
import HermesBotUI
import HermesKit
import Testing
@testable import HermesBot
@testable import HermesBotCore
import PretendGateway

@MainActor
struct MentionTests {
    private let book: MentionBook = {
        var book = MentionBook()
        let look = AvatarLook(shape: AvatarShape.allCases[0], color: AvatarColor.allCases[0])
        book.byHandle["hermes"] = .init(id: "default", name: "Hermes", look: look)
        book.byHandle["trips"] = .init(id: "trips", name: "Trips", look: look)
        book.byHandle["garden-ops"] = .init(id: "garden-ops", name: "Garden Ops", look: look)
        book.byHandle["plans-"] = .init(id: "plans-", name: "Plans", look: look)
        return book
    }()

    private func drawn(_ words: String) -> (String, [String]) {
        let text = Mentions.drawn(AttributedString(words), book)
        return (String(text.characters), text.runs.compactMap { $0[MentionKey.self]?.id })
    }

    @Test func aHandleThatIsABotIsDrawnAsItsName() {
        #expect(drawn("ask @trips and @Hermes today").0 == "ask Trips and Hermes today")
        #expect(drawn("ask @trips and @Hermes today").1 == ["trips", "default"])
        // A full stop or colon is the sentence's, with or without a space after it.
        #expect(drawn("tell @garden-ops.").0 == "tell Garden Ops.")
        #expect(drawn("@trips: when do we leave?").0 == "Trips: when do we leave?")
        #expect(drawn("@trips:when do we leave?").0 == "Trips:when do we leave?")
        #expect(drawn("see @trips.then go").0 == "see Trips.then go")
        // A handle may end in a hyphen; a dash after one that does not is the sentence's.
        #expect(drawn("ask @plans- today").1 == ["plans-"])
        #expect(drawn("ask @trips- today").0 == "ask Trips- today")
        #expect(drawn("(@trips)").0 == "(Trips)")
    }

    @Test func anythingElseStaysAsTyped() {
        #expect(drawn("cc @nobody-here").0 == "cc @nobody-here")
        #expect(drawn("mail me@trips or see a/@trips").0 == "mail me@trips or see a/@trips")
        #expect(drawn("@tripsy and @trips2").0 == "@tripsy and @trips2")
        #expect(drawn("no handles here").1.isEmpty)
        // A bot of another machine is not the bot here of that name.
        #expect(drawn("ask @trips@mini").0 == "ask @trips@mini")
        #expect(Mentions.drawn(AttributedString("@trips"), .none) == AttributedString("@trips"))
    }

    @Test func aHandleInCodeIsLeftAsWritten() throws {
        let text = try AttributedString(markdown: "run `ping @trips` then ask @trips", options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        let drawn = Mentions.drawn(text, book)
        #expect(String(drawn.characters) == "run ping @trips then ask Trips")
        let blocks = [
            StyledBlock(id: 0, kind: .code, raw: "@trips", text: AttributedString("@trips")),
            StyledBlock(id: 1, kind: .paragraph, raw: "@trips", text: AttributedString("@trips")),
        ]
        let shown = Mentions.drawn(blocks, book)
        #expect(String(shown[0].text.characters) == "@trips")
        #expect(String(shown[1].text.characters) == "Trips")
        // A quote is drawn by other means and stays as written.
        let quote = Mentions.drawn([StyledBlock(id: 0, kind: .quote, raw: "@trips", text: AttributedString("@trips"))], book)
        #expect(String(quote[0].text.characters) == "@trips")
    }

    @Test func aFindIsMarkedInTheNameAsShown() {
        let blocks = Mentions.drawn([StyledBlock(id: 0, kind: .paragraph, raw: "ask @trips today", text: AttributedString("ask @trips today"))], book)
        // The name is what is looked through, and a mark in it keeps it a mention.
        #expect(ChatFind.matches(of: "Trips", in: [("m", blocks)]).count == 1)
        #expect(ChatFind.matches(of: "@trips", in: [("m", blocks)]).isEmpty)
        let marked = ChatFind.marked(blocks[0].text, query: "rip", current: nil, theme: Theme(.dark))
        #expect(String(marked.characters) == "ask Trips today")
        #expect(marked.runs.filter { $0[MentionKey.self] != nil }.map { String(marked[$0.range].characters) }.joined() == "Trips")
    }

    @Test func aFaceIsTheSamePictureEachTimeItIsSet() throws {
        let look = AvatarLook(shape: AvatarShape.allCases[0], color: AvatarColor.allCases[0])
        let first = try #require(Mentions.face(look, side: 14, dark: true))
        // The same object, so text holding it is the same text to AppKit on a redraw.
        #expect(Mentions.face(look, side: 14, dark: true) === first)
        #expect(Mentions.face(look, side: 14, dark: false) !== first)
        #expect(first.bounds.width == 14)
    }

    @Test func aBotsNameLeadsToItsChat() throws {
        let link = try #require(Mentions.link(to: "garden-ops"))
        #expect(Mentions.bot(of: link) == "garden-ops")
        // Any other address is not one of ours, and is opened as a link is.
        #expect(Mentions.bot(of: try #require(URL(string: "https://example.com/bot/garden"))) == nil)
        #expect(Mentions.bot(of: try #require(URL(string: "hermesbot://bot/"))) == nil)
    }

    @Test func theNameKeepsWhatWasAroundItAndIsBold() throws {
        let text = try AttributedString(markdown: "*ask @trips now*", options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        let run = try #require(Mentions.drawn(text, book).runs.first { $0[MentionKey.self] != nil })
        #expect(run.inlinePresentationIntent?.contains(.emphasized) == true)
        #expect(run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
    }

    @Test func aBotsChatOffersTheOtherBotsByHandleOrName() async throws {
        let pretend = try await Pretend()
        let roster = RosterModel(gateway: (pretend.address, "demo"))
        await roster.load()
        let main = try #require(roster.mainBot)
        let trips = try #require(roster.bots.first { $0.id == "trips" })
        // The main bot answers to hermes; a bot is never offered in its own chat.
        #expect(roster.handle(of: main) == "hermes")
        #expect(roster.handle(of: trips) == "trips")
        #expect(!roster.mentionChoices(for: "", in: ChatTarget(main)).contains { $0.id == main.id })
        #expect(roster.mentionChoices(for: "", in: ChatTarget(trips)).contains { $0.id == main.id })
        #expect(roster.mentionChoices(for: "her", in: ChatTarget(trips)).map(\.id) == [main.id])
        #expect(roster.mentionChoices(for: "tr", in: ChatTarget(main)).map(\.id) == ["trips"])
        #expect(roster.mentionChoices(for: "zz", in: ChatTarget(main)).isEmpty)
        #expect(roster.mentionBook.byHandle["hermes"]?.id == main.id)
    }

    @Test func aRequestsTermsAndADeliveryAreNotShownAsWords() async throws {
        let pretend = try await Pretend(whenBusy: "botmessage")
        let roster = RosterModel(gateway: (pretend.address, "demo"))
        await roster.load()
        let main = try #require(roster.mainBot)
        let chat = roster.chat(for: main)
        await chat.load(main, from: roster)
        // What Trips needs back is not part of what it said.
        let fromTrips = try #require(chat.items.compactMap { item -> BotMessage? in
            if case .fromBot(_, let message) = item, message.handle == "trips" { message } else { nil }
        }.first)
        #expect(!fromTrips.words.contains("Reply needed"))
        #expect(fromTrips.expecting == "yes or no, and what to set up")
        // The job that carried a message to Trips is its answer arriving.
        let delivery = try #require(chat.items.compactMap { item -> BackgroundNotice.Delivery? in
            if case .notice(_, let notice) = item { notice.delivery } else { nil }
        }.first)
        #expect(delivery == .init(profile: "trips", handle: "trips", outcome: .answered))
    }
}
