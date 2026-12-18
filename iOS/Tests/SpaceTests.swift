import Foundation
@testable import HermesBotCore
import Testing
@testable import Hermes_Bot

@MainActor
struct SpaceTests {
    @Test func onlyKnownInstructionsCollapseAndWordsStayEditable() throws {
        let path = "/project/Days off.html"
        for request in [SpaceRequest.build, .ask(path), .schedule(path), .redesign(path)] {
            let prompt = "Move the chart up.\n\nKeep my colors."
            let result = try #require(SpaceRequest.split(request.message(prompt)))
            #expect(result.request == request)
            #expect(result.body == prompt)
            #expect(request.message(result.body) == request.message(prompt))
            #expect(SpaceRequest.split(request.message(""))?.body == "")
        }
        #expect(SpaceRequest.split("[Hermie Space] Extra instructions\n\nMake a page") == nil)
        #expect(SpaceRequest.split(SpaceRequest.ask("@file:other.html").message("Read")) == nil)
        #expect(SpaceRequest.split(SpaceRequest.ask("a.html\nExtra").message("Read")) == nil)
    }

    @Test func currentTemplateHidesImplementationAndAlteredPrefixDoesNot() throws {
        let question = "Should I pack a coat?"
        let request = SpaceRequest.ask("/a.html").message(question)
        #expect(SpaceRequest.split(request)?.body == question)
        #expect(SpaceRequest.split(request.replacingOccurrences(of: "\n\n", with: " Altered.\n\n")) == nil)
        #expect(ChatFind.shownBlocks(of: .user(id: 1, text: request), in: ChatModel())?.first?.raw == question)
    }

    @Test func spacesDoNotCreateAThirdConversationMode() {
        let roster = RosterModel(readsEnvironment: false)
        let turn = ModeTurn()
        turn.select(.spaces, on: roster)
        #expect(turn.selected(roster) == .spaces)
        #expect(roster.appMode == .bots)
        turn.select(.chats, on: roster)
        #expect(roster.appMode == .chats)
        turn.select(.bots, on: roster)
        #expect(turn.selected(roster) == .bots)
    }
}
