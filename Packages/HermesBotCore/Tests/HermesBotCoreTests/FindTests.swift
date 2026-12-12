import HermesBotUI
import HermesKit
import SwiftUI
import Testing
@testable import HermesBotCore

/// Finding words in a chat: the matching both apps share.
@MainActor
struct FindTests {
    /// Find reads a stored message as its bubble shows it: what was attached for the bot
    /// is not looked through.
    @Test func findReadsASentMessageAsItsBubbleShowsIt() {
        let stored = "see this @file:attachments/notes.txt\n\n--- Attached Context ---\n\n📄 @file:attachments/notes.txt (3 tokens)\n```\nsecret words\n```\n@image:/tmp/a.png\n[screenshot]"
        let chat = ChatModel()
        let blocks = ChatFind.shownBlocks(of: .user(id: 4, text: stored), in: chat) ?? []
        let words = blocks.map { String($0.text.characters) }.joined()
        #expect(!words.contains("secret"))
        #expect(!words.contains("@image"))
        #expect(ChatFind.matches(of: "secret", in: [("user-4", blocks)]).isEmpty)
        #expect(ChatFind.shownBlocks(of: .date(.now), in: chat) == nil)
    }

    private func block(_ id: Int, _ kind: ReplyBlock.Kind, _ text: String) -> StyledBlock {
        StyledBlock(id: id, kind: kind, raw: text, text: AttributedString(text))
    }

    @Test func findLooksThroughEveryBlockWithWordsInOrder() {
        var table = block(2, .table, "")
        table.cells = [[AttributedString("Café"), AttributedString("x")], [AttributedString("cafe au lait"), AttributedString("CAFE")]]
        let messages: [(id: TranscriptItem.ID, blocks: [StyledBlock])] = [
            ("user-1", [block(0, .paragraph, "Where's the café?")]),
            ("bot-2", [block(0, .heading(2), "Cafés"), block(1, .code, "cafe --open"), table, block(3, .file, "/tmp/cafe.png"), block(4, .quote, "cafe, cafe")]),
        ]
        let found = ChatFind.matches(of: " CAFE ", in: messages)
        typealias M = ChatFind.Match
        let expected: [M] = [
            M(item: "user-1", block: 0, index: 0),
            M(item: "bot-2", block: 0, index: 0),
            M(item: "bot-2", block: 1, index: 0),
            M(item: "bot-2", block: 2, cell: 0, index: 0),
            M(item: "bot-2", block: 2, cell: 2, index: 0),
            M(item: "bot-2", block: 2, cell: 3, index: 0),
            M(item: "bot-2", block: 4, index: 0),
            M(item: "bot-2", block: 4, index: 1),
        ]
        #expect(found == expected)
        #expect(ChatFind.matches(of: "   ", in: messages).isEmpty)
        #expect(ChatFind.matches(of: "tea", in: messages).isEmpty)
    }

    @Test func findsDoNotOverlapAndAreMarkedTheOneGoneToApart() {
        let theme = Theme(.dark)
        #expect(ChatFind.ranges(of: "aa", in: AttributedString("aaaaa")).count == 2)
        let marked = ChatFind.marked(AttributedString("one two one"), query: "one", current: 1, theme: theme)
        let behind = marked.runs.map(\.backgroundColor)
        #expect(behind == [theme.findMatch, nil, theme.findCurrent])
    }

    @Test func returnStepsThroughTheFindsGoingRound() {
        let all = [ChatFind.Match(item: "a", block: 0, index: 0), .init(item: "b", block: 0, index: 0), .init(item: "b", block: 0, index: 1)]
        #expect(ChatFind.step(-1, from: all[1], in: all) == all[0])
        #expect(ChatFind.step(-1, from: all[0], in: all) == all[2])
        #expect(ChatFind.step(1, from: all[2], in: all) == all[0])
        #expect(ChatFind.step(-1, from: nil, in: all) == all[2])
        #expect(ChatFind.step(1, from: nil, in: []) == nil)
    }

    /// On a coloured bubble the finds take the bubble's own colour for them, and the one gone
    /// to the selection colour with the page's words.
    @Test func findsOnAColouredBubbleStayReadable() {
        let theme = Theme(.light)
        let marked = ChatFind.markedOnBubble(AttributedString("one two one"), query: "one", current: 1, bubble: .red, theme: theme)
        let runs = Array(marked.runs)
        #expect(runs.map(\.backgroundColor) == [AvatarColor.red.findMatch(.light), nil, theme.findCurrent])
        #expect(runs.map(\.foregroundColor) == [nil, nil, theme.text])
    }
}
