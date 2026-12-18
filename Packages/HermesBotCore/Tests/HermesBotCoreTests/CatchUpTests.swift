import Foundation
import HermesKit
import PretendGateway
import Testing
@testable import HermesBotCore

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct CatchUpTests {
    private func until(_ condition: () -> Bool) async throws {
        let limit = Date.now.addingTimeInterval(12)
        while !condition() {
            try #require(Date.now < limit)
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    @Test func lookingDoesNotReadAndReadMarksSurviveReload() async throws {
        let gateway = try await Pretend()
        let owner = RosterModel(gateway: (gateway.address, "demo"))
        owner.isLookedAt = false
        await owner.load()
        let garden = try #require(owner.bots.first { $0.id == "garden" })
        #expect(owner.catchUp.isEmpty)
        #expect(await owner.markAsUnread(garden) == nil)
        let original = owner.readMark(of: garden.id)
        let first = try #require(owner.catchUp.first)
        #expect(first.id == .bot(garden.id))
        #expect(first.section == .update)
        #expect(owner.catchUpPreview(for: first) == owner.rowPreview(for: garden))
        #expect(owner.readMark(of: garden.id) == original)
        #expect(owner.unread.contains(garden.id))

        let reloaded = RosterModel(gateway: (gateway.address, "demo"))
        reloaded.isLookedAt = false
        await reloaded.load()
        #expect(reloaded.catchUp.map(\.id) == [.bot(garden.id)])
        let current = try #require(reloaded.bots.first { $0.id == garden.id })
        #expect(await reloaded.markAsRead(current) == nil)
        #expect(reloaded.catchUp.isEmpty)
        await reloaded.load()
        #expect(reloaded.catchUp.isEmpty)
    }

    @Test func decisionOverridesWorkAndUnreadWithoutMixingRegularChats() async throws {
        let gateway = try await Pretend()
        let owner = RosterModel(gateway: (gateway.address, "demo"))
        await owner.load()
        let bot = try #require(owner.mainBot)
        let chat = owner.chat(for: bot)
        await chat.load(bot, from: owner)
        owner.isLookedAt = false
        // An active conversation outside Bots must never be surfaced here.
        owner.chats[ChatTarget.regularKey("other")] = chat
        let garden = try #require(owner.bots.first { $0.id == "garden" })
        #expect(await owner.markAsUnread(garden) == nil)
        chat.draft = "ask me approve"
        chat.send(to: bot, through: owner)
        #expect(owner.catchUp.map(\.section) == [.update, .working])
        try await until { chat.questions.isWaiting }
        #expect(owner.catchUp.map(\.id) == [.bot(bot.id), .bot(garden.id)])
        #expect(owner.catchUp.map(\.section) == [.decision, .update])
        let decision = try #require(owner.catchUp.first)
        #expect(owner.catchUpPreview(for: decision) == "Waiting for approval")
        chat.stop(bot)
        try await until { !chat.isWorking }
        #expect(!owner.catchUp.contains { $0.section == .decision })
    }

    @Test(arguments: ["clarify", "secret"])
    func showsTheCurrentQuestionButNeverTheCredentialPrompt(kind: String) async throws {
        let gateway = try await Pretend()
        let owner = RosterModel(gateway: (gateway.address, "demo"))
        await owner.load()
        let bot = try #require(owner.mainBot)
        let chat = owner.chat(for: bot)
        await chat.load(bot, from: owner)
        owner.isLookedAt = false
        chat.draft = "ask me \(kind) quick"
        chat.send(to: bot, through: owner)
        try await until { chat.questions.isWaiting }
        let item = try #require(owner.catchUp.first)
        #expect(item.section == .decision)
        let line = owner.catchUpPreview(for: item)
        #expect(line == (kind == "clarify" ? "Which backup should I check first?" : "Waiting for a secret"))
        chat.stop(bot)
        try await until { !chat.isWorking }
    }

    @Test func onlyListedGroupsParticipateAndTheirIDsRemainDistinctFromBots() async throws {
        let gateway = try await Pretend()
        let owner = RosterModel(gateway: (gateway.address, "demo"))
        await owner.load()
        let garden = try #require(owner.bots.first { $0.id == "garden" })
        #expect(await owner.markAsUnread(garden) == nil)
        let group = GroupChat(id: garden.id, name: "Team", members: [])
        let room = owner.room(for: group)
        room.status = GroupStatus(isWorking: true)
        #expect(owner.catchUp.map(\.id) == [.bot(garden.id)])
        owner.groupState.phase = .loaded
        owner.groupState.groups = [group]
        #expect(owner.catchUp.map(\.id) == [.bot(garden.id), .group(group.id)])
        room.status = GroupStatus(approvals: [.init(memberID: "a", taskID: "t", generation: 1,
                                                    requestID: "r", command: "private", description: "")])
        #expect(owner.catchUp.map(\.id) == [.group(group.id), .bot(garden.id)])
        #expect(owner.catchUp.map(\.section) == [.decision, .update])
        let decision = try #require(owner.catchUp.first)
        #expect(owner.catchUpPreview(for: decision) == "Waiting for approval")
        owner.groupState.deleting.insert(group.id)
        #expect(owner.catchUp.map(\.id) == [.bot(garden.id)])
    }

    @Test func anUnreadGroupWithoutLocalHistoryKeepsItsPlaceAndItsReadMark() async throws {
        let gateway = try await Pretend()
        let owner = RosterModel(gateway: (gateway.address, "demo"))
        await owner.load()
        let group = GroupChat(id: "weekend", name: "", members: [.init(id: "a", profile: "garden", handle: "garden")], latestSeq: 8)
        owner.groupState.phase = .loaded
        owner.groupState.groups = [group]
        owner.groupState.held.read[group.id] = 5
        let update = try #require(owner.catchUp.first)
        #expect(update.id == .group(group.id))
        #expect(owner.catchUpPreview(for: update) == "Unread message")
        #expect(owner.groupState.rooms[group.id] == nil)
        #expect(owner.groupState.seen(group.id) == 5)
        owner.groupState.held.read[group.id] = 8
        #expect(owner.catchUp.isEmpty)
    }
}
