import Foundation
import HermesKit
import PretendGateway
import Testing
@testable import HermesBotCore

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ChatGoalTests {
    @Test func hiddenResumeCannotReplaceAnInlinePagesLastMessage() {
        let page = ChatMessage(id: 1, role: "assistant", text: "A trip planner")
        let tap = ChatMessage(id: 2, role: "user", text: "Show flights", displayKind: "hidden")
        let resume = ChatMessage(id: 3, role: "user", text: "[Continuing toward your standing goal]\nGoal: Compare flights",
                                 displayKind: "hidden")
        let id = TranscriptItem.bot(id: page.id, text: page.text).id
        let block = StyledBlock(id: 0, kind: .page, raw: "/trip.html", text: AttributedString())
        let gate = ChatMessage(id: 4, role: "user", text: "[Continuing toward your standing goal — a quality gate failed]\nGoal: Compare flights",
                               displayKind: "hidden")
        let lines = ChatModel.pageLines(in: [page, tap, resume, gate], styled: [id: [block]])
        #expect(lines.values.first?.words == tap.text)
    }

    @Test func goalsAreReadWithoutOpeningAndOnlyResumeSends() async throws {
        let gateway = try await Pretend(whenBusy: "teamwork")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.bots.first { $0.id == "trips" })
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        let client = try await roster.liveClient()
        let goals = chat.goals
        await goals.read(bot, in: roster)
        let active = try #require(goals.current(bot, in: roster))
        #expect(active.goal?.status == .active)
        #expect(active.goal?.turns == 3)
        #expect(chat.liveChat(on: client) == nil)
        let observe = Task { await goals.follow(bot, in: roster) }
        defer { observe.cancel() }
        chat.draft = "Keep me"
        #expect(await goals.change(.control(.pause), from: active, for: bot, in: roster))
        let paused = try #require(goals.current(bot, in: roster))
        #expect(paused.goal?.status == .paused)
        #expect(chat.sendCount == 0)
        #expect(await goals.change(.control(.resume), from: paused, for: bot, in: roster))
        await chat.settled()
        // The judge's update follows message.complete, without another view appearance.
        for _ in 0..<100 where goals.current(bot, in: roster)?.goal?.turns != 1 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let resumed = try #require(goals.current(bot, in: roster))
        #expect(resumed.goal?.turns == 1)
        #expect(resumed.goal?.status == .active)
        #expect(await goals.change(.control(.clear), from: resumed, for: bot, in: roster))
        #expect(goals.current(bot, in: roster)?.goal == nil)
        #expect(chat.sendCount == 1)
        let messages = try await client.chatMessages(sessionID: "chat-trips", profile: "trips")
        let prompts = messages.filter { $0.text.hasPrefix("[Continuing toward your standing goal]") }
        #expect(prompts.count == 1)
        #expect(prompts.first?.isHidden == true)
        #expect(!chat.items.contains { if case .user(_, let text) = $0 { text.hasPrefix("[Continuing") } else { false } })
        #expect(chat.draft == "Keep me")
    }

    @Test func creationUsesLiteralWordsAndCannotOverwriteOrReplay() async throws {
        let gateway = try await Pretend(whenBusy: "teamwork")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        await roster.readCommands()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        let goals = chat.goals
        await goals.read(bot, in: roster)
        let empty = try #require(goals.current(bot, in: roster))
        let file = PickedFile(name: "todo.txt", data: Data("draft".utf8), type: "text/plain", isPicture: false)
        try #require(chat.acceptShare("Not my goal", files: [file]))
        let change = ChatGoals.Change.start("  Pause the subscription\n before Friday  ")
        async let first = goals.change(change, from: empty, for: bot, in: roster)
        async let second = goals.change(change, from: empty, for: bot, in: roster)
        let results = await [first, second]
        #expect(results.filter { $0 }.count == 1)
        await chat.settled()
        let current = try #require(goals.current(bot, in: roster))
        #expect(current.goal?.title == "Pause the subscription before Friday")
        #expect(chat.sendCount == 1)
        #expect(chat.items.filter { if case .user(_, "Pause the subscription before Friday") = $0 { true } else { false } }.count == 1)
        #expect(chat.draft == "Not my goal")
        #expect(chat.attachments == [file])
        #expect(!(await goals.change(.start("Replace it"), from: current, for: bot, in: roster)))
        #expect(chat.sendCount == 1)
    }

    @Test func concurrentChangeAndLostTargetRefuseWrites() async throws {
        let gateway = try await Pretend(whenBusy: "teamwork")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.bots.first { $0.id == "trips" })
        let chat = roster.chat(for: bot)
        let goals = chat.goals
        await goals.read(bot, in: roster)
        let shown = try #require(goals.current(bot, in: roster))
        let client = try await roster.liveClient()
        let id = try #require(bot.chat?.liveID)
        _ = try await client.runCommand("/goal -- Different task", in: LiveChat(sessionID: id), profile: bot.name)
        #expect(!(await goals.change(.control(.clear), from: shown, for: bot, in: roster)))
        let updated = try #require(goals.current(bot, in: roster))
        #expect(updated.goal?.title == "Different task")
        roster.chats[bot.id] = ChatModel()
        #expect(!(await goals.change(.control(.clear), from: updated, for: bot, in: roster)))
        #expect(try await client.goal(in: id, profile: bot.name) == updated)
    }

    @Test func deliveryRechecksTheExactGoalAndPreservesDraftOnFailure() async throws {
        let gateway = try await Pretend(whenBusy: "teamwork")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.bots.first { $0.id == "trips" })
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        chat.draft = "Keep this"
        let client = try await roster.liveClient()
        let open = try await chat.liveChat(of: bot, on: client, through: roster)
        let target = try #require(GoalTarget(bot, roster))
        let saved = try await client.goal(in: open.sessionID, profile: bot.id)
        let delivery = GoalDelivery(target: target, connection: client, session: open.sessionID,
                                    saved: saved, resuming: true)
        _ = try await client.changeGoal(.pause, in: open.sessionID, profile: bot.id)
        try #require(chat.sendGoalTurn("Stale continuation", for: bot, through: roster, delivery: delivery))
        await chat.settled()
        #expect(chat.draft == "Keep this")
        #expect(chat.sendProblem != nil)
        let messages = try await client.chatMessages(sessionID: target.root, profile: bot.id)
        #expect(!messages.contains { $0.text == "Stale continuation" })
    }

    @Test func existingGoalWinsEvenWhenReviewStartedWithAnEmptySlot() async throws {
        let gateway = try await Pretend(whenBusy: "teamwork")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        await roster.readCommands()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        let goals = chat.goals
        await goals.read(bot, in: roster)
        let shown = try #require(goals.current(bot, in: roster))
        let client = try await roster.liveClient()
        let session = try #require(bot.chat?.liveID)
        _ = try await client.runCommand("/goal -- Started on my Mac", in: LiveChat(sessionID: session), profile: bot.name)
        #expect(!(await goals.change(.start("Started on my phone"), from: shown, for: bot, in: roster)))
        #expect(goals.current(bot, in: roster)?.goal?.title == "Started on my Mac")
        #expect(chat.sendCount == 0)
        #expect(try await client.goal(in: session, profile: bot.name).goal?.title == "Started on my Mac")
    }

    @Test func lastKnownGoalSurvivesDisconnectAndTheNextConnectionReadsChanges() async throws {
        let gateway = try await Pretend(whenBusy: "teamwork")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.bots.first { $0.id == "trips" })
        let goals = roster.chat(for: bot).goals
        let first = try await roster.liveClient()
        let connection = roster.connectionID
        await goals.read(bot, in: roster)
        let active = try #require(goals.current(bot, in: roster))
        await first.disconnect()
        await goals.read(bot, in: roster)
        #expect(goals.current(bot, in: roster) == active)
        #expect(goals.problem != nil)
        let next = try await roster.liveClient()
        #expect(roster.connectionID != connection)
        let id = try #require(bot.chat?.liveID)
        _ = try await next.changeGoal(.pause, in: id, profile: bot.name)
        let observe = Task { await goals.follow(bot, in: roster) }
        defer { observe.cancel() }
        for _ in 0..<100 where goals.current(bot, in: roster)?.goal?.status != .paused {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(goals.current(bot, in: roster)?.goal?.status == .paused)
        #expect(goals.problem == nil)
        #expect(!(await goals.change(.control(.clear), from: active, for: bot, in: roster)))
        #expect(goals.problem != nil)
        #expect(try await next.goal(in: id, profile: bot.name).goal?.status == .paused)
    }

    @Test func missingMethodsAndUnstartedChatsStayUnavailable() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let client = try await roster.liveClient()
        await roster.readCommands()
        #expect(roster.offeredCommands.contains("goal"))
        for bot in roster.bots {
            let chat = roster.chat(for: bot)
            await chat.goals.read(bot, in: roster)
            #expect(chat.goals.current(bot, in: roster) == nil)
            #expect(!chat.goals.canCreate(in: roster))
            #expect(chat.liveChat(on: client) == nil)
        }
        #expect(roster.goalsUnsupportedOn === client)
    }
}
