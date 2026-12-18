import Foundation
import HermesKit
import PretendGateway
import Testing
@testable import HermesBotCore

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct DecisionRecoveryTests {
    private func soon(_ what: String, within seconds: Double = 10, _ isSo: () -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(seconds)
        while !isSo() {
            try #require(Date.now < deadline, "Still waiting for \(what)")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @discardableResult
    private func ask(_ pretend: Pretend, _ path: String) async throws -> JSONValue {
        var request = URLRequest(url: URL(string: "http://\(pretend.address)/api/\(path)")!)
        request.setValue("demo", forHTTPHeaderField: "X-Hermes-Session-Token")
        let (data, response) = try await URLSession.shared.data(for: request)
        try #require((response as? HTTPURLResponse)?.statusCode == 200)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// The phone kept the chat in memory, but lost the stream while in the background.
    /// Tapping the reply notification brings that same chat back, without a second send.
    @Test(arguments: [false, true])
    func returningFromAReplyNotificationClearsTheInterruptedStreamWarning(regular: Bool) async throws {
        let pretend = try await Pretend(whenBusy: regular ? "authority" : "interrupt")
        let alerts = WaitingAlerts.silent()
        let roster = RosterModel(gateway: (pretend.address, "demo"), alerts: alerts)
        await roster.load()
        let target: ChatTarget
        if regular {
            let saved = try #require(roster.regularChats.first { $0.id == "reg-yesterday" })
            roster.selectRegularChat(saved.id)
            target = ChatTarget(saved)
        } else {
            let bot = try #require(roster.mainBot)
            roster.selectedID = bot.id
            target = ChatTarget(bot)
        }
        let chat = roster.chat(for: target)
        await chat.load(target, from: roster)
        let question = "Check the forecast for the weekend"
        chat.draft = question
        try #require(chat.send(to: target, through: roster))
        roster.isLookedAt = false
        try await soon("tool work") { chat.progress?.steps.isEmpty == false }
        try await ask(pretend, "drop")
        try await soon("the interrupted stream") { !chat.isWorking }
        // Exercise both a return with no intervening refresh and one where an
        // early read has the question and tool call but no answer yet.
        if regular {
            await chat.load(target, from: roster)
            #expect(chat.latest?.words == question)
            #expect(chat.latest?.answer == nil)
        }
        #expect(chat.sendProblem != nil)

        // Wait for the gateway to have a reply without reconnecting the app.
        let web = try #require(roster.webClient)
        let id = try #require(target.storedChat?.id)
        let deadline = Date.now.addingTimeInterval(10)
        while try await web.chatMessages(sessionID: id, profile: target.profile).last?.text.contains("everything arrived") != true {
            try #require(Date.now < deadline)
            try await Task.sleep(for: .milliseconds(100))
        }
        alerts.selectBot(target.key)
        roster.isLookedAt = true
        roster.cameToFront()
        try await soon("the stored answer") { chat.latest?.words == question && chat.latest?.answer != nil }
        #expect(chat.sendProblem == nil)
        #expect(chat.items.filter { if case .user(_, question) = $0 { true } else { false } }.count == 1)
        #expect(chat.draft.isEmpty)
    }

    @Test func aLostStreamNeedsANewReplyToTheRightMessage() {
        let question = "What's the weather?"
        let previous = [
            ChatMessage(id: 1, role: "user", text: question),
            ChatMessage(id: 2, role: "assistant", text: "Sunny yesterday.")
        ]
        let working = previous + [
            ChatMessage(id: 3, role: "user", text: question),
            ChatMessage(id: 4, role: "assistant", text: "Checking.", toolCalls: ["weather"]),
            ChatMessage(id: 5, role: "tool", text: "Cloudy")
        ]
        let other = [
            ChatMessage(id: 7, role: "user", text: "What's next on my calendar?"),
            ChatMessage(id: 8, role: "assistant", text: "Lunch.")
        ]
        let reply = ChatMessage(id: 6, role: "assistant", text: "Cloudy today.")
        #expect(!ChatModel.hasStoredReply(to: question, after: 2, in: previous))
        #expect(!ChatModel.hasStoredReply(to: question, after: 2, in: working))
        #expect(!ChatModel.hasStoredReply(to: question, after: 2, in: working + other))
        #expect(ChatModel.hasStoredReply(to: question, after: 2, in: working + [reply] + other))
    }

    /// The old showing is never actionable after a disconnect, even when Hermes still
    /// wants the same answer. Coming back skips the watch's initial three-second wait.
    @Test(arguments: ["interrupt", "authority"])
    func reconnectFindsTheExactRequestAndOnlyTakesOneAnswer(_ mode: String) async throws {
        let pretend = try await Pretend(whenBusy: mode)
        let roster = RosterModel(gateway: (pretend.address, "demo"))
        await roster.load()
        let garden = try #require(roster.bots.first { $0.id == "garden" })
        let questions = roster.chat(for: garden).questions
        try await ask(pretend, "ask?bot=garden&kind=approve&push=1")
        try await soon("the approval") { !questions.cards.isEmpty }
        let original = try #require(questions.cards.first)
        questions.shown(original.instance)
        try await soon("the arrival guard") { questions.mayAct(original.instance) }
        try await ask(pretend, "drop")
        try await soon("the lost question") { !questions.lost.isEmpty }
        // A snapshot already in transit at disconnect cannot re-enable the old card.
        roster.chatOpened(LiveChat(sessionID: original.question.sessionID, waiting: [original.question]), of: garden, on: original.client)
        #expect(questions.open.isEmpty)
        roster.cameToFront()
        try await soon("the recovered question", within: 2.5) { !questions.cards.isEmpty }
        let again = try #require(questions.cards.first)
        #expect(again.question.id == original.question.id)
        #expect(again.instance != original.instance)
        #expect(again.client !== original.client)
        #expect(questions.all.count == 1)
        #expect(!questions.answer(original.instance, with: .approval(.once), for: garden))
        questions.shown(again.instance)
        try await soon("the new arrival guard") { questions.mayAct(again.instance) }
        #expect(questions.answer(again.instance, with: .approval(.deny), for: garden))
        #expect(!questions.answer(again.instance, with: .approval(.once), for: garden))
        try await soon("the answer to settle") { questions.open.isEmpty }
        #expect(!questions.answer(again.instance, with: .approval(.once), for: garden))
        try await soon("the turn to finish") { roster.bots.first { $0.id == garden.id }?.chat?.preview.contains("deny") == true }
        let status = try await ask(pretend, "status")
        guard case .array(let answers)? = status["answers"] else { Issue.record("Missing answers"); return }
        #expect(answers.count == 1)
        #expect(answers.first?["result"]?["choice"] == .string("deny"))
    }

    /// The older route has no settlement event. The turn is still running, now asking about
    /// a folder. A notification for the command must not leave that old choice available.
    @Test func returningToAnAttachedChatReplacesAnApprovalAnsweredElsewhere() async throws {
        let pretend = try await Pretend()
        let roster = RosterModel(gateway: (pretend.address, "demo"))
        await roster.load()
        let garden = try #require(roster.bots.first { $0.id == "garden" })
        let questions = roster.chat(for: garden).questions
        try await ask(pretend, "ask?bot=garden&kind=approve%20folder")
        try await soon("the command") { !questions.cards.isEmpty }
        let first = try #require(questions.cards.first)
        try await ask(pretend, "let-go")
        let other = RosterModel(gateway: (pretend.address, "demo"))
        await other.load()
        let there = other.chat(for: garden).questions
        try await soon("the command on the second device") { !there.cards.isEmpty }
        let command = try #require(there.cards.first)
        try #require(command.question.id == first.question.id)
        there.shown(command.instance)
        try await soon("the arrival guard") { there.mayAct(command.instance) }
        try #require(there.answer(command.instance, with: .approval(.deny), for: garden))
        try await soon("the next question") { there.cards.first.map { $0.instance != command.instance } == true }
        let folder = try #require(there.cards.first?.question)
        #expect(questions.cards.contains { $0.question.id == first.question.id })
        roster.cameToFront()
        try await soon("only the folder") { questions.cards.map(\.question.id) == [folder.id] }
        #expect(questions.cards.first?.client === first.client)
        #expect(!questions.answer(first.instance, with: .approval(.once), for: garden))
    }

    @Test func aRegularChatAnsweredDuringDisconnectionStopsNeedingRecovery() async throws {
        let pretend = try await Pretend(whenBusy: "authority")
        let roster = RosterModel(gateway: (pretend.address, "demo"))
        await roster.load()
        let regular = try #require(roster.regularChats.first { $0.id == "reg-yesterday" })
        let questions = roster.chat(for: ChatTarget(regular)).questions
        try await ask(pretend, "ask?chat=reg-yesterday&kind=approve&push=1")
        try await soon("the approval in the regular chat") { !questions.cards.isEmpty }
        let asked = try #require(questions.cards.first)
        try await ask(pretend, "drop")
        try await soon("the lost approval") { !questions.lost.isEmpty }
        let other = GatewayClient(endpoint: try #require(GatewayEndpoint(pretend.address)), token: "demo")
        await other.connect()
        let snapshot = try await other.openChat(regular.chatRef, profile: regular.profile)
        let elsewhere = try #require(snapshot.waiting.first)
        try #require(elsewhere.id == asked.question.id)
        try await other.answer(elsewhere, with: .approval(.once), profile: regular.profile)
        roster.cameToFront()
        try await soon("the question to be reconciled") { questions.lost.isEmpty }
        #expect(!roster.isWaiting(for: regular))
        #expect(questions.open.isEmpty)
        #expect(questions.all.first?.instance == asked.instance)
        #expect(!questions.answer(asked.instance, with: .approval(.deny), for: ChatTarget(regular)))
        await other.disconnect()
    }

    @Test func aGroupAnswerFromAnotherDeviceClearsOnReconnect() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let suite = "DecisionRecoveryTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        try await soon("the groups") { !roster.groups.isEmpty }
        let group = try #require(roster.groups.first { $0.id == "room-weekend" })
        let room = roster.room(for: group)
        try await soon("the log") { room.phase == .loaded }
        room.draft = "@garden ask me approve"
        roster.send(in: group)
        try await soon("the approval") { roster.isWaiting(group) && room.reading == nil }
        let approval = try #require(room.status.approvals.first)
        let previous = try #require(room.statusClient)
        try await ask(pretend, "drop")
        let other = GatewayClient(endpoint: try #require(GatewayEndpoint(pretend.address)), token: "demo")
        await other.connect()
        try await other.answer(approval, inGroup: group.id, allow: false)
        roster.cameToFront()
        try await soon("the group on the new socket") { room.statusClient !== previous && !roster.isWaiting(group) }
        roster.answer(approval, in: group, allow: true)
        #expect(room.answering.isEmpty)
        #expect(room.problem == nil)
        await other.disconnect()
    }

    @Test func aSnapshotCannotSettleANewerShowingOrAnAnswerInFlight() async throws {
        let endpoint = try #require(GatewayEndpoint("127.0.0.1:1"))
        let first = GatewayClient(endpoint: endpoint, token: "demo")
        let next = GatewayClient(endpoint: endpoint, token: "demo")
        let questions = ChatQuestions()
        let question = BotQuestion(id: "a", sessionID: "s", route: .prompt(generation: 1),
                                   kind: .approval(Approval(subject: .command("ls"), choices: [.once, .deny])))
        questions.ask(question, on: first)
        let before = questions.open
        questions.lost(on: first)
        questions.reconcile(before, with: LiveChat(sessionID: "s"), on: first)
        #expect(questions.lost.count == 1)
        questions.ask(question, on: next)
        let recovered = try #require(questions.cards.first)
        questions.reconcile(before, with: LiveChat(sessionID: "s"), on: next)
        questions.reconcile([recovered], with: LiveChat(sessionID: "another"), on: next)
        #expect(questions.cards == [recovered])
        questions.shown(recovered.instance)
        try await soon("the arrival guard") { questions.mayAct(recovered.instance) }
        let bot = try JSONDecoder().decode(Bot.self, from: Data(#"{"name":"garden"}"#.utf8))
        #expect(questions.answer(recovered.instance, with: .approval(.once), for: bot))
        questions.reconcile([recovered], with: LiveChat(sessionID: "s"), on: next)
        #expect(questions.cards.first?.state == .answering)
        questions.lost(on: next)
        questions.ask(question, on: first)
        await Task.yield()
        #expect(questions.cards.first?.state == .open)
        #expect(questions.cards.first?.instance != recovered.instance)
    }
}
