import Foundation
import HermesBotUI
import HermesKit
import Testing
@testable import HermesBotCore
import PretendGateway

/// What a bot's face is told as the bot works, against the pretend gateway.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct FaceWorkTests {
    private func open(_ pretend: Pretend) async throws -> (RosterModel, Bot, ChatModel) {
        let roster = RosterModel(gateway: (pretend.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        return (roster, bot, chat)
    }

    /// Every stage the face goes through, until something is so.
    private func stages(_ chat: ChatModel, within seconds: Double = 20, until done: () -> Bool) async throws -> [FaceWork.Stage?] {
        var seen: [FaceWork.Stage?] = []
        let deadline = Date.now.addingTimeInterval(seconds)
        while true {
            if seen.isEmpty || seen.last! != chat.work?.stage { seen.append(chat.work?.stage) }
            if done() { return seen }
            try #require(Date.now < deadline, "Still waiting after \(seconds) seconds, having seen \(seen)")
            try await Task.sleep(for: .milliseconds(4))
        }
    }

    @Test func itWaitsWorksWritesIsPleasedAndRests() async throws {
        let pretend = try await Pretend()
        let (roster, bot, chat) = try await open(pretend)
        #expect(chat.work == nil)
        #expect(roster.work(of: bot) == nil)

        chat.draft = "what's for dinner?"
        chat.send(to: bot, through: roster)
        #expect(chat.work?.stage == .waiting)
        #expect(roster.work(of: bot) == chat.work, "the sidebar's face is told the same as the chat's")
        let seen = try await stages(chat, within: 40) { chat.work == nil }
        #expect(seen.first == .waiting)
        #expect(seen.contains(.working))
        #expect(seen.contains(.writing))
        #expect(seen.suffix(2) == [.done, nil])
        #expect(!seen.contains(.settling))
    }

    @Test func oneRunOfItIsTheSameWork() async throws {
        let pretend = try await Pretend()
        let (roster, bot, chat) = try await open(pretend)
        chat.draft = "slow one"
        chat.send(to: bot, through: roster)
        let first = try #require(chat.work)
        _ = try await stages(chat) { chat.work?.stage == .working }
        #expect(chat.work?.seed == first.seed)
        #expect(chat.work?.began == first.began)
        chat.stop(bot)
        _ = try await stages(chat) { !chat.isWorking }
    }

    @Test func stoppedItGoesBackToRestWithNothingMadeOfIt() async throws {
        let pretend = try await Pretend()
        let (roster, bot, chat) = try await open(pretend)
        chat.draft = "slow one"
        chat.send(to: bot, through: roster)
        _ = try await stages(chat) { chat.work?.stage == .writing || chat.work?.stage == .working }
        chat.stop(bot)
        #expect(chat.work?.stage == .stopping)
        let seen = try await stages(chat) { chat.work == nil }
        #expect(seen.contains(.settling))
        #expect(!seen.contains(.done))
    }

    @Test func aGatewayThatIsGoneGetsNoHappyFace() async throws {
        let pretend = try await Pretend()
        let (roster, bot, chat) = try await open(pretend)
        pretend.process.terminate()
        pretend.process.waitUntilExit()
        try await Task.sleep(for: .milliseconds(200))
        chat.draft = "quick hello"
        chat.send(to: bot, through: roster)
        let seen = try await stages(chat, within: 60) { chat.work == nil }
        #expect(!seen.contains(.done))
        #expect(seen.contains(.settling))
    }

    @Test func aBotWaitingOnThePersonIsAwakeAndStill() async throws {
        let pretend = try await Pretend()
        let (roster, bot, chat) = try await open(pretend)
        chat.draft = "quick, ask me approve"
        chat.send(to: bot, through: roster)
        _ = try await stages(chat) { chat.questions.isWaiting }
        #expect(chat.work == .asking)
        #expect(roster.work(of: bot) == .asking)
        chat.stop(bot)
        _ = try await stages(chat) { chat.work == nil }
    }

    /// The chat is followed a while longer once a turn is over, in case another begins. The
    /// face is done with it at once, the mark in the chat stays away, and one that does
    /// begin is work again.
    @Test(arguments: ["steers", "interrupt", "queue", "authority"])
    func itIsPleasedTheMomentTheAnswerIsOver(whenBusy: String) async throws {
        let pretend = try await Pretend(whenBusy: whenBusy)
        let (roster, bot, chat) = try await open(pretend)
        chat.draft = "quick hello"
        chat.send(to: bot, through: roster)
        _ = try await stages(chat) { chat.work?.stage == .writing }
        if whenBusy != "authority" {
            chat.draft = "quick, make it 10"
            chat.send(to: bot, through: roster)
        }
        var pleasedWhileFollowed = false
        let seen = try await stages(chat, within: 40) {
            if chat.work?.stage == .done, chat.isWorking {
                pleasedWhileFollowed = true
                if chat.isWaitingForWords { Issue.record("the mark stood in the chat with the answer over") }
            }
            return chat.work == nil
        }
        #expect(chat.sendProblem == nil)
        #expect(pleasedWhileFollowed)
        #expect(seen.suffix(2) == [.done, nil], "\(seen)")
    }
}
