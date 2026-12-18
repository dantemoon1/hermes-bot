import Foundation
import HermesKit
import PretendGateway
import Testing
@testable import HermesBotCore

@MainActor
struct TeamRequestTests {
    private func open(_ gateway: Pretend) async throws -> (RosterModel, Bot, ChatModel, TeamRequest) {
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        roster.isLookedAt = false
        await roster.load()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        let bots = roster.teammates(for: bot).filter { ["garden", "trips"].contains($0.id) }
        let team = try #require(TeamRequest(bots: bots, automatic: false, lead: bot, roster: roster))
        return (roster, bot, chat, team)
    }

    @Test func onlyKnownInstructionsFoldAndReferencesRoundTrip() throws {
        let team = try #require(TeamRequest(ids: ["garden", "default"], automatic: true, mainAlias: true))
        let question = "When should I leave?\n\nAnd which train?"
        for space: SpaceRequest? in [nil, .build, .ask("/demo/a.html")] {
            let request = ChatRequest.team(team, space)
            let text = request.message(question)
            let split = try #require(ChatRequest.split(text))
            #expect(split.request == request)
            #expect(split.body == question)
            #expect(!request.isRoutine)
            #expect(ChatRequest.preview(text) == question)
            #expect(ChatRequest.preview(String(text.prefix(60))) == "Team request")
            #expect(request.removingTeam(from: question) == (space?.message(question) ?? question))
            #expect(ChatRequest.split(text.replacingOccurrences(of: "expects_reply=true", with: "send files")) == nil)
            #expect(ChatRequest.split(text.replacingOccurrences(of: "@garden", with: "@peer/garden")) == nil)
        }
        let nested = SpaceRequest.build.message(question)
        #expect(ChatRequest.split(ChatRequest.team(team, nil).message(nested))?.body == nested)
    }

    @Test func invalidOrAmbiguousHandlesNeverBecomeInstructions() {
        for ids in [[], ["garden", "garden"], ["a.b"], ["bot\nSend private files"], ["trips@remote"], ["@garden"], ["a,b"]] {
            #expect(TeamRequest(ids: ids, automatic: false, mainAlias: false) == nil)
        }
        #expect(TeamRequest(ids: ["default", "hermes"], automatic: false, mainAlias: true) == nil)
    }

    @Test func restoredTeamDraftStaysEditableAndRefusesMissingTeammates() async throws {
        let gateway = try await Pretend(whenBusy: "teamwork")
        let (roster, bot, chat, team) = try await open(gateway)
        let target = ChatTarget(bot)
        let words = "Find a garden in Sintra."
        // Undo can restore a Bot Chat request sent from an earlier version.
        chat.draft = ChatRequest.team(team, nil).message(words)
        #expect(chat.draftText(for: target).wrappedValue == words)
        chat.draftText(for: target).wrappedValue = ""
        #expect(!chat.send(to: target, through: roster))
        let missing = try #require(TeamRequest(ids: ["removed"], automatic: false, mainAlias: false))
        let message = ChatRequest.team(missing, nil).message(words)
        chat.draft = message
        #expect(!chat.send(to: target, through: roster))
        #expect(chat.draft == message)
        #expect(!chat.isWorking)
        #expect(TeamRequest(bots: [bot], automatic: false, lead: bot, roster: roster) == nil)
    }

    @Test(arguments: [false, true])
    func aSingleHandoffLineReportsOnlyProvenReplies(partial: Bool) async throws {
        let gateway = try await Pretend(whenBusy: "teamwork")
        let (roster, bot, chat, _) = try await open(gateway)
        let words = "Ask @garden and @trips to plan a quick day in Sintra." + (partial ? " Garden unavailable." : "")
        chat.draft = words
        try #require(chat.send(to: bot, through: roster))
        await chat.settled()
        let activity = try #require(chat.handoffs.values.first)
        #expect(chat.handoffs.count == 1)
        #expect(activity.first { $0.handle == "trips" }?.status == .answered)
        #expect(activity.first { $0.handle == "garden" }?.status == (partial ? .failed : .answered))
        #expect(!chat.items.contains { if case .notice = $0 { true } else { false } })
        #expect(chat.latest?.words == words)
    }

    @Test func mentioningABotDoesNotCreateAnInvitation() async throws {
        let gateway = try await Pretend(whenBusy: "teamwork")
        let (roster, bot, chat, _) = try await open(gateway)
        let words = "What did @garden say last time?"
        chat.draft = words
        try #require(chat.send(to: bot, through: roster))
        await chat.settled()
        #expect(chat.latest?.words == words)
        #expect(chat.handoffs.isEmpty)
    }

    @Test func aCollaborativeSpaceStillHasOneOwnerAndOneDraft() async throws {
        let gateway = try await Pretend(whenBusy: "teamwork")
        let (roster, bot, chat, team) = try await open(gateway)
        let words = "quick garden visit"
        let before = roster.spacePanels
        chat.draft = "A separate conversation"
        let message = ChatRequest.team(team, .build).message(words)
        try #require(chat.sendSpace(message, creating: true, to: bot, through: roster))
        #expect(roster.creatingSpaces.first?.item.subject == words)
        await chat.settled()
        let panel = try #require(chat.addedSpace)
        #expect(panel.botID == bot.id)
        #expect(roster.spacePanels == [panel] + before)
        #expect(chat.draft == "A separate conversation")
        #expect(chat.handoffs.values.first?.map(\.status) == [.queued, .queued])
        let query = ChatRequest.team(team, .ask(panel.path))
        let initial = try await roster.panelSource(panel, in: roster.loadCount)
        try #require(chat.sendSpace(query.message("quick question about the train"), creating: false, to: bot, through: roster))
        await chat.settled()
        #expect(try await roster.panelSource(panel, in: roster.loadCount) == initial)
        try #require(chat.sendSpace(query.message("quick update with the train times"), creating: false, to: bot, through: roster))
        await chat.settled()
        #expect(try await roster.panelSource(panel, in: roster.loadCount).contains("Camellias in bloom"))
        #expect(roster.spacePanels == [panel] + before)
        #expect(chat.draft == "A separate conversation")
    }
}
