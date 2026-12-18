import HermesBotUI
import Testing
@testable import HermesBotCore

@MainActor struct ReplyCardTests {
    @Test func sameRowsCanChangeIntentAndSearchFindsHiddenRows() throws {
        let table = "| Day | Orders |\n| --- | --- |\n| Mon | 1 |\n| Tue | 2 |\n| Wed | 3 |\n| Thu | 4 |"
        let chart = ChatModel.style(reply: "::trend{}\n" + table)
        let other = ChatModel.style(reply: "::metrics{}\n" + table, reusing: chart)
        #expect(chart.first?.presentation == .trend)
        #expect(other.first?.presentation == .metrics)
        #expect(ChatModel.style(reply: table, reusing: other).first?.presentation == nil)
        let match = try #require(ChatFind.matches(of: "Thu", in: [("bot-1", other)]).first)
        #expect(match.cell == 8)
        let marked = ChatFind.marked(other, in: "bot-1", query: "Thu", current: match, theme: Theme(.light))
        #expect(marked.first?.showsSearchMatches == true)
        #expect(other.first?.showsSearchMatches == false)
    }

    @Test func longHistoryKeepsBlocksStable() {
        let raw = "::metrics{}\n| Name | Value |\n| --- | --- |\n| Leads | 18 |"
        let messages = (0..<500).map { (id: "bot-\($0)", blocks: ChatModel.style(reply: raw)) }
        #expect(ChatFind.matches(of: "Leads", in: messages).count == 500)
        #expect(ChatModel.style(reply: raw, reusing: messages[0].blocks) == messages[0].blocks)
    }

    @Test func onlyAdjacentRasterFilesShareAGallery() {
        let reply = "MEDIA:/a.JPG\nMEDIA:/b.png\nMEDIA:/c.svg\nMEDIA:/d.gif\n\nA note\n\nMEDIA:/e.bmp"
        let blocks = ChatModel.style(reply: reply)
        let grouped = ReplyRun.group(blocks, galleries: true)
        #expect(grouped.map { $0.blocks.count } == [2, 1, 1, 1, 1])
        #expect(grouped.flatMap { $0.blocks } == blocks)
        #expect(ReplyRun.group(blocks, galleries: false).count == blocks.count)
        #expect(ReplyRun.group(ChatModel.style(reply: reply, files: false), galleries: true).count == blocks.count)
    }
}
