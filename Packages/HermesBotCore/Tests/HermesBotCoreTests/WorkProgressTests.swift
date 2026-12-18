import Foundation
import HermesBotUI
import HermesKit
import Testing
@testable import HermesBotCore
import PretendGateway

@Suite(.serialized, .timeLimit(.minutes(1)))
@MainActor struct WorkProgressTests {
    private func until(_ condition: () -> Bool) async throws {
        let limit = Date().addingTimeInterval(15)
        while !condition() {
            try #require(Date() < limit)
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    @Test func recoveryConsidersEveryHandleForTheSameChat() {
        let idle = ChatAtWork(id: "first", storedID: "same", status: "idle")
        let active = ChatAtWork(id: "second", storedID: "same", status: "working")
        let waiting = ChatAtWork(id: "third", storedID: "same", status: "waiting")
        #expect(RosterModel.workCheck([idle, active], matching: ["same"]) == .running)
        #expect(RosterModel.workCheck([idle, active, waiting], matching: ["same"]) == .waiting)
        #expect(RosterModel.workCheck([idle, active, waiting], matching: ["other"]) == .ended)
    }

    private func open(_ pretend: Pretend) async throws -> (RosterModel, Bot, ChatModel) {
        let roster = RosterModel(gateway: (pretend.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        return (roster, bot, chat)
    }

    @Test func progressStaysThroughStreamedSentencesAndStopping() async throws {
        let pretend = try await Pretend()
        let (roster, bot, chat) = try await open(pretend)
        chat.draft = "quick but slow"
        chat.send(to: bot, through: roster)
        let start = try #require(chat.progress?.began)
        let scroll = chat.scrollCount
        try await until { chat.work?.stage == .writing }
        #expect(!chat.isWaitingForWords)
        #expect(chat.progress == WorkProgress(began: start))
        #expect(chat.transcript == chat.items)
        guard case .activity(_, ["notes"])? = chat.transcript.dropLast().last else {
            Issue.record("The finished tool should appear just before the streamed text")
            return
        }
        try await until {
            guard case .bot(_, let text)? = chat.transcript.last else { return false }
            return text.contains("one. Still")
        }
        #expect(chat.canStop)
        #expect(chat.progress == WorkProgress(began: start))
        #expect(chat.scrollCount == scroll)
        chat.stop(bot)
        #expect(chat.progress == WorkProgress(began: start, stopping: true))
        try await until { !chat.isWorking }
        #expect(chat.progress == nil)
    }

    @Test func progressResumesAfterAnAnswerAndEndsBeforeTheChatStopsListening() async throws {
        let pretend = try await Pretend(whenBusy: "authority")
        let (roster, bot, chat) = try await open(pretend)
        chat.draft = "quick ask me approve"
        chat.send(to: bot, through: roster)
        let start = try #require(chat.progress?.began)
        try await until { chat.questions.isWaiting }
        #expect(chat.progress == nil)
        let asked = try #require(chat.questions.open.first)
        chat.questions.shown(asked.instance)
        try await until { chat.questions.mayAct(asked.instance) }
        try #require(chat.questions.answer(asked.instance, with: .approval(.once), for: bot))
        try await until { chat.work?.stage == .writing }
        #expect(chat.progress == WorkProgress(began: start))
        try await until { chat.work?.stage == .done }
        #expect(chat.isWorking)
        #expect(chat.progress == nil)
        try await until { !chat.isWorking }
        #expect(chat.progress == nil)
    }

    @Test func creationCardFollowsTheQuestionAndStopsWithTheRequest() async throws {
        let pretend = try await Pretend(whenBusy: "authority")
        let (roster, bot, chat) = try await open(pretend)
        try #require(chat.sendSpace("quick ask me approve", creating: true, to: bot, through: roster))
        let id = try #require(chat.spaceCreation?.id)
        try await until { chat.questions.isWaiting }
        #expect(roster.creatingSpaces.first?.item.status == .waiting)
        chat.dismissCreation(id)
        #expect(chat.spaceCreation?.id == id)
        let asked = try #require(chat.questions.open.first)
        chat.questions.shown(asked.instance)
        try await until { chat.questions.mayAct(asked.instance) }
        try #require(chat.questions.answer(asked.instance, with: .approval(.once), for: bot))
        try await until { chat.work?.stage == .writing }
        #expect(chat.spaceCreation?.status == .creating)
        await chat.settled()
        #expect(chat.spaceCreation?.status == .review)
        chat.dismissCreation(id)
        #expect(roster.creatingSpaces.isEmpty)
    }

    @Test func oneProgressBubbleAndOneClockThroughTheQuestion() async throws {
        let pretend = try await Pretend()
        let (roster, bot, chat) = try await open(pretend)
        #expect(roster.conversationWork.isEmpty)
        chat.draft = "ask me approve"
        chat.send(to: bot, through: roster)
        let start = try #require(chat.progress?.began)
        try await until { chat.progress?.steps.count == 1 }
        #expect(chat.progress?.steps.first?.title == "Notes")
        #expect(chat.transcript.count + 1 == chat.items.count)
        #expect(roster.conversationWork == [.init(target: .bot(bot.id), began: start, needsAnswer: false)])
        #expect(await roster.checkWork(.bot(bot.id)) == .running)
        try await until { chat.questions.isWaiting }
        #expect(chat.progress == nil)
        #expect(chat.transcript.count == chat.items.count)
        #expect(roster.conversationWork == [.init(target: .bot(bot.id), began: start, needsAnswer: true)])
        #expect(await roster.checkWork(.bot(bot.id)) == .waiting)
        let asked = try #require(chat.questions.open.first)
        #expect(chat.decisionRow(asked.question.id) == "decision-\(asked.id)")
        #expect(chat.decisionRow("unrelated") == nil)
        chat.stop(bot)
        try await until { !chat.isWorking && roster.conversationWork.isEmpty }
        #expect(await roster.checkWork(.bot(bot.id)) == .ended)
    }

    @Test func theTeamKeepsOneStartAcrossHandoffsAndPausesForDecisions() throws {
        let roster = RosterModel(readsEnvironment: false)
        let room = GroupRoom(id: "weekend")
        roster.groupState.rooms["weekend"] = room
        room.status = GroupStatus(isWorking: true, work: [.init(memberID: "a", status: "running"), .init(memberID: "b", status: "queued")])
        let start = try #require(room.workBegan)
        room.status = GroupStatus(isWorking: true, work: [.init(memberID: "b", status: "running")])
        #expect(roster.conversationWork == [.init(target: .group("weekend"), began: start, needsAnswer: false)])
        room.status = GroupStatus(approvals: [.init(memberID: "b", taskID: "t", generation: 1, requestID: "q", command: "date", description: "")])
        #expect(roster.conversationWork == [.init(target: .group("weekend"), began: start, needsAnswer: true)])
        room.status = GroupStatus()
        #expect(roster.conversationWork.isEmpty)
        #expect(room.workBegan == nil)
    }
}
