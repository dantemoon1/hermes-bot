import HermesBotUI
import HermesKit
import SwiftUI
import Testing
@testable import HermesBot
@testable import HermesBotCore

/// Going between bots by the keyboard, finding words in a chat, and the chat's text size.
@MainActor
struct ShortcutTests {
    private let order = ["default", "garden", "cafe", "tools"]

    @Test func aPlaceInTheRosterIsABotCountingTheMainBotFirst() {
        #expect(BotOrder.bot(at: 1, in: order) == "default")
        #expect(BotOrder.bot(at: 4, in: order) == "tools")
        #expect(BotOrder.bot(at: 5, in: order) == nil)
        #expect(BotOrder.bot(at: 0, in: order) == nil)
    }

    @Test func previousAndNextStopAtTheEnds() {
        #expect(BotOrder.step(1, from: "default", in: order) == "garden")
        #expect(BotOrder.step(-1, from: "garden", in: order) == "default")
        #expect(BotOrder.step(-1, from: "default", in: order) == nil)
        #expect(BotOrder.step(1, from: "tools", in: order) == nil)
        // With none showing, or one that has gone, the first.
        #expect(BotOrder.step(1, from: nil, in: order) == "default")
        #expect(BotOrder.step(1, from: "gone", in: order) == "default")
        #expect(BotOrder.step(1, from: nil, in: []) == nil)
    }

    @Test func viewUnreadGoesToTheNextUnreadGoingRound() {
        #expect(BotOrder.nextUnread(after: "cafe", in: order, unread: ["garden", "tools"]) == "tools")
        #expect(BotOrder.nextUnread(after: "tools", in: order, unread: ["garden", "tools"]) == "garden")
        // The one showing is not gone to again.
        #expect(BotOrder.nextUnread(after: "garden", in: order, unread: ["garden"]) == nil)
        #expect(BotOrder.nextUnread(after: nil, in: order, unread: ["cafe"]) == "cafe")
        #expect(BotOrder.nextUnread(after: nil, in: [], unread: ["cafe"]) == nil)
    }

    @Test func backAndForwardGoThroughTheBotsViewed() {
        var history = BotHistory()
        let all: Set = ["a", "b", "c"]
        // a, then b, then c.
        history.left("a")
        history.left("b")
        #expect(history.goForward(from: "c", among: all) == nil)
        #expect(history.goBack(from: "c", among: all) == "b")
        #expect(history.goBack(from: "b", among: all) == "a")
        #expect(history.goBack(from: "a", among: all) == nil)
        #expect(history.goForward(from: "a", among: all) == "b")
        // Choosing another bot from here drops what was ahead.
        history.left("b")
        #expect(history.goForward(from: "a", among: all) == nil)
        #expect(history.goBack(from: "a", among: all) == "b")
    }

    @Test func aBotNoLongerThereIsPassedOver() {
        var history = BotHistory()
        history.left("a")
        history.left("gone")
        #expect(history.goBack(from: "c", among: ["a", "c"]) == "a")
        #expect(history.goBack(from: "a", among: ["gone"]) == nil)
    }

    /// Finds marked by the shared matching are carried into the text a reply's paragraphs
    /// are shown in.
    @Test func findsAreCarriedIntoFlowingText() {
        let theme = Theme(.dark)
        let marked = ChatFind.marked(AttributedString("one two one"), query: "one", current: 1, theme: theme)
        let flowing = ChatView.flowing([StyledBlock(id: 0, kind: .paragraph, raw: "", text: marked)], theme)
        #expect(flowing.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil)
        #expect(flowing.attribute(.backgroundColor, at: 4, effectiveRange: nil) == nil)
    }

    /// On the person's bubble the words take the colour that reads on it, and the find gone
    /// to keeps the words that read on its own ground.
    @Test func wordsOnTheBubbleTakeItsColour() {
        let theme = Theme(.light)
        func color(_ text: NSAttributedString, at index: Int) -> NSColor? {
            (text.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor)?.usingColorSpace(.sRGB)
        }
        let plain = StyledBlock(id: 0, kind: .paragraph, raw: "one two", text: AttributedString("one two"))
        let dark = NSColor(AvatarColor.yellow.words(.light)).usingColorSpace(.sRGB)
        #expect(color(ChatView.flowing([plain], theme, on: .red), at: 0) == NSColor(Color.white).usingColorSpace(.sRGB))
        #expect(color(ChatView.flowing([plain], theme, on: .yellow), at: 0) == dark)
        #expect(color(ChatView.flowing([plain], Theme(.dark), on: .ink), at: 0) == dark)
        let twice = StyledBlock(id: 0, kind: .paragraph, raw: "one two two", text: AttributedString("one two two"))
        let found = ChatFind.marked([twice], in: "a", query: "two", current: .init(item: "a", block: 0, index: 0), theme: theme, on: .red)
        let shown = ChatView.flowingText(found, theme, on: .red)
        #expect(color(shown.text, at: 0) == NSColor(Color.white).usingColorSpace(.sRGB))
        #expect(color(shown.text, at: 4) == NSColor(theme.text).usingColorSpace(.sRGB))
        // The other find keeps the bubble's words, on the bubble's own ground for a find.
        #expect(color(shown.text, at: 8) == NSColor(Color.white).usingColorSpace(.sRGB))
        #expect(shown.text.attribute(.backgroundColor, at: 8, effectiveRange: nil) as? NSColor == NSColor(AvatarColor.red.findMatch(.light)))
        // Not taken for words that have only just arrived.
        #expect(shown.grey == nil)
    }

    @Test func zoomGoesByStepsAndStopsAtTheEnds() {
        #expect(TextZoom.step(1, from: 1) == 1.15)
        #expect(TextZoom.step(-1, from: 1) == 0.85)
        #expect(TextZoom.step(-1, from: 0.85) == 0.85)
        #expect(TextZoom.step(1, from: 1.75) == 1.75)
        // Whatever was kept, one of the steps.
        #expect(TextZoom.clamped(9) == 1.75)
        #expect(TextZoom.step(1, from: 1.2) == 1.3)
        // The text of a reply is set at the size asked for.
        let text = ChatView.flowing([StyledBlock(id: 0, kind: .paragraph, raw: "Hi", text: AttributedString("Hi"))], Theme(.light), zoom: 1.5)
        #expect((text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize == 21)
    }

    @Test func theShortcutsListedAreTheOnesTheAppHas() {
        let titles = (ShortcutList.left + ShortcutList.right).flatMap(\.shortcuts).map(\.title)
        // Nothing the reference has and this app does not: voice, skills, connected apps.
        for absent in ["Dictate", "Skills", "Connect apps", "Switch Bots", "Add selection to chat"] {
            #expect(!titles.contains(absent))
        }
        #expect(titles.contains("Find in chat"))
    }
}
