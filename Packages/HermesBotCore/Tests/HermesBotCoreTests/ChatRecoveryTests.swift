import Foundation
import HermesKit
import PretendGateway
import Testing
@testable import HermesBotCore

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ChatRecoveryTests {
    private func request(_ gateway: Pretend, _ path: String) async throws -> JSONValue {
        let url = try #require(URL(string: "http://\(gateway.address)/api/\(path)"))
        let (data, response) = try await URLSession.shared.data(from: url)
        try #require((response as? HTTPURLResponse)?.statusCode == 200)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    @Test(arguments: [false, true])
    func anEarlyReadAfterDisconnectKeepsTheStreamedWords(regular: Bool) async throws {
        let gateway = try await Pretend(whenBusy: regular ? "authority" : "interrupt")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let target: ChatTarget
        if regular {
            target = ChatTarget(try #require(roster.regularChats.first { $0.id == "reg-yesterday" }))
        } else {
            target = ChatTarget(try #require(roster.mainBot))
        }
        let chat = roster.chat(for: target)
        await chat.load(target, from: roster)
        let question = "quick check the weather in Lisbon for the next three days"
        chat.draft = question
        try #require(chat.send(to: target, through: roster))
        chat.draft = "Keep this for later"
        let deadline = Date.now.addingTimeInterval(12)
        while chat.isWaitingForWords {
            try #require(Date.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        chat.leave()
        _ = try await request(gateway, "drop")
        await chat.settled()
        guard case .bot(let id, let partial) = chat.items.last, id < 0, !partial.isEmpty else {
            Issue.record("Expected a partial live answer")
            return
        }
        await chat.load(target, from: roster)
        #expect(chat.items.last == .bot(id: id, text: partial))
        #expect(chat.sendProblem != nil)
        while chat.sendProblem != nil {
            try #require(Date.now < deadline)
            try await Task.sleep(for: .milliseconds(100))
            await chat.load(target, from: roster)
        }
        #expect(chat.latest?.words == question)
        #expect(chat.latest?.answer != nil)
        #expect(chat.items.filter { if case .user(_, question) = $0 { true } else { false } }.count == 1)
        #expect(chat.draft == "Keep this for later")
        #expect(try await request(gateway, "status")["order"] == .array([.string("submit")]))
    }

    @Test func aStaleDraftLoadCannotClearAPromotedChat() async throws {
        let gateway = try await Pretend()
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        roster.startNewRegularChat()
        let chat = roster.chat(for: .draft())
        await chat.load(.draft(), from: roster)
        chat.draft = "quick start this chat"
        try #require(chat.send(to: .draft(), through: roster))
        await chat.settled()
        let saved = chat.items
        try #require(!saved.isEmpty)
        chat.draft = "The next question"
        await chat.load(.draft(), from: roster)
        #expect(chat.items == saved)
        #expect(!chat.send(to: .draft(), through: roster))
        #expect(chat.draft == "The next question")
    }

    @Test func anOldChatCannotStartASendOnAReplacementRoster() async throws {
        let gateway = try await Pretend()
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        chat.draft = "Keep this here"
        let other = try await Pretend()
        let replacement = RosterModel(gateway: (other.address, "demo"))
        await replacement.load()
        let sameName = try #require(replacement.mainBot)
        #expect(!chat.send(to: sameName, through: replacement))
        await chat.settled()
        #expect(chat.draft == "Keep this here")
        #expect(try await request(other, "status")["order"] == .array([]))
        chat.abandon()
        #expect(!chat.send(to: bot, through: roster))
    }

    /// The older route names each picture by a place only this send was given, so
    /// history can confirm the share even without its receipt.
    @Test(arguments: [false, true], ["", "next"])
    func anUnconfirmedShareKeepsItsReviewUntilHistoryCatchesUp(filesOnly: Bool, next: String) async throws {
        let gateway = try await Pretend(whenBusy: "defer-submit")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        var outcomes: [Bool] = []
        let review = ShareReview(begin: {}, finish: { outcomes.append($0) })
        let files = [PickedFile(name: "photo.png", data: Data([1]), type: "image/png", isPicture: true)]
        try #require(chat.acceptShare(filesOnly ? "" : "/help", files: files, review: review))
        chat.submit(to: bot, through: roster)
        chat.draft = next
        await chat.settled()
        #expect(chat.draft == (filesOnly ? next : (next.isEmpty ? "/help" : "/help\nnext")))
        #expect(chat.attachments == files)
        #expect(chat.shareReview === review)
        #expect(outcomes.isEmpty)
        _ = try await request(gateway, "publish-submits")
        await chat.load(bot, from: roster)
        #expect(chat.draft == next)
        #expect(chat.attachments.isEmpty)
        #expect(chat.shareReview == nil)
        await chat.load(bot, from: roster)
        #expect(outcomes == [true])
        #expect(try await request(gateway, "status")["order"] == .array([.string("submit")]))
    }

    /// Stored rows carry no submission ID. When another device sends the same words
    /// and files, or the same words with a different picture, after the boundary
    /// and this send was lost, history alone must not retire the saved share.
    @Test(arguments: ["words", "file", "picture"])
    func aCompetingSendAfterTheBoundaryCannotRetireASavedShare(kind: String) async throws {
        let gateway = try await Pretend(whenBusy: "defer-submit")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        var outcomes: [Bool] = []
        let review = ShareReview(begin: {}, finish: { outcomes.append($0) })
        let words = kind == "file" ? "" : "/help"
        func files(_ byte: UInt8) -> [PickedFile] {
            switch kind {
            case "file": [PickedFile(name: "draft.txt", data: Data([1]), type: "text/plain", isPicture: false)]
            case "picture": [PickedFile(name: "photo.png", data: Data([byte]), type: "image/png", isPicture: true)]
            default: []
            }
        }
        let ours = files(1)
        try #require(chat.acceptShare(words, files: ours, review: review))
        chat.submit(to: bot, through: roster)
        await chat.settled()
        try #require(chat.shareReview === review)

        // Another device sends a lookalike. Only its submission reaches history.
        let other = RosterModel(gateway: (gateway.address, "demo"))
        await other.load()
        let otherChat = other.chat(for: bot)
        await otherChat.load(bot, from: other)
        try #require(otherChat.acceptShare(words, files: files(2)))
        otherChat.submit(to: bot, through: other)
        await otherChat.settled()
        _ = try await request(gateway, "publish-submits")

        for _ in 0..<2 {
            await chat.load(bot, from: roster)
            #expect(chat.draft == words)
            #expect(chat.attachments == ours)
            #expect(chat.shareReview === review)
            #expect(chat.sendProblem != nil)
            #expect(outcomes.isEmpty)
        }
        #expect(try await request(gateway, "status")["order"] == .array([.string("submit"), .string("submit")]))
    }

    /// The session authority moves each picture when it accepts the message, so a
    /// same-caption, same-count row from another device looks identical to this one.
    @Test func aSessionAuthorityPictureShareStaysForReview() async throws {
        let gateway = try await Pretend(whenBusy: "authority")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        var outcomes: [Bool] = []
        let review = ShareReview(begin: {}, finish: { outcomes.append($0) })
        let caption = "Our garden lose prompt receipt"
        let ours = [PickedFile(name: "photo.png", data: Data([0x89, 0x50, 0x4E, 0x47, 1]), type: "image/png", isPicture: true)]
        try #require(chat.acceptShare(caption, files: ours, review: review))
        chat.submit(to: bot, through: roster)
        await chat.settled()

        let other = RosterModel(gateway: (gateway.address, "demo"))
        await other.load()
        let otherChat = other.chat(for: bot)
        await otherChat.load(bot, from: other)
        let theirs = [PickedFile(name: "photo.png", data: Data([0x89, 0x50, 0x4E, 0x47, 2]), type: "image/png", isPicture: true)]
        try #require(otherChat.acceptShare(caption, files: theirs))
        otherChat.submit(to: bot, through: other)
        await otherChat.settled()

        for _ in 0..<2 {
            await chat.load(bot, from: roster)
            #expect(chat.draft == caption)
            #expect(chat.attachments == ours)
            #expect(chat.shareReview === review)
            #expect(chat.sendProblem != nil)
            #expect(outcomes.isEmpty)
        }
    }

    /// An ordinary draft still settles on a matching row, pictures and all.
    @Test func aSessionAuthorityPictureDraftStillSettlesFromHistory() async throws {
        let gateway = try await Pretend(whenBusy: "authority")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        let caption = "Our garden lose prompt receipt"
        let ours = [PickedFile(name: "photo.png", data: Data([0x89, 0x50, 0x4E, 0x47, 1]), type: "image/png", isPicture: true)]
        try #require(chat.acceptShare(caption, files: ours))
        chat.submit(to: bot, through: roster)
        await chat.settled()
        await chat.load(bot, from: roster)
        #expect(chat.draft.isEmpty)
        #expect(chat.attachments.isEmpty)
        #expect(chat.sendProblem == nil)
    }

    @Test func removingAChatElsewhereClearsItsTranscriptAndLiveSessionButKeepsTheDraft() async throws {
        let gateway = try await Pretend()
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        let client = try await roster.liveClient()
        _ = try await chat.liveChat(of: bot, on: client, through: roster)
        try #require(!chat.items.isEmpty)
        chat.draft = "Keep this draft"
        _ = try await request(gateway, "remove-bot-chat")
        try #require(await roster.refreshBots())
        let current = try #require(roster.mainBot)
        try #require(current.chat == nil)
        await chat.load(bot, from: roster)
        #expect(chat.phase == .loaded)
        #expect(chat.items.isEmpty)
        #expect(chat.latest == nil)
        #expect(chat.liveChat(on: client) == nil)
        #expect(chat.draft == "Keep this draft")
        try #require(chat.send(to: current, through: roster))
        await chat.settled()
        #expect(chat.latest?.words == "Keep this draft")
    }

    @Test(arguments: [false, true])
    func anotherDevicesIdenticalMessageCannotConfirmTheNextSend(leave: Bool) async throws {
        let gateway = try await Pretend(whenBusy: "defer-submit")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        if leave { chat.leave() }
        roster.selectedID = nil

        let other = RosterModel(gateway: (gateway.address, "demo"))
        await other.load()
        let otherChat = other.chat(for: bot)
        await otherChat.load(bot, from: other)
        let question = "Check again"
        otherChat.draft = question
        try #require(otherChat.send(to: bot, through: other))
        await otherChat.settled()
        _ = try await request(gateway, "publish-submits")
        try #require(chat.latest?.words != question)

        // The cached transcript can be behind even in a continuously open view.
        chat.draft = question
        try #require(chat.send(to: bot, through: roster))
        chat.draft = "Another draft"
        await chat.settled()
        #expect(chat.latest?.words == question)
        #expect(chat.sendProblem != nil)
        #expect(chat.draft == question + "\nAnother draft")
        _ = try await request(gateway, "publish-submits")
        await chat.load(bot, from: roster)
        #expect(chat.draft == "Another draft")
        #expect(chat.sendProblem == nil)
        #expect(try await request(gateway, "status")["order"] == .array([.string("submit"), .string("submit")]))
    }

    @Test func aFailedBoundaryReadCannotRetireAnUnconfirmedShare() async throws {
        let gateway = try await Pretend(whenBusy: "no-send-boundary")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        let words = "/help lose prompt receipt"
        let review = ShareReview(begin: {}, finish: { _ in Issue.record("Settled without a boundary") })
        try #require(chat.acceptShare(words, files: [], review: review))
        chat.submit(to: bot, through: roster)
        await chat.settled()
        await chat.load(bot, from: roster)
        #expect(chat.latest?.words == words)
        #expect(chat.sendProblem != nil)
        #expect(chat.draft == words)
        #expect(chat.shareReview === review)
        #expect(try await request(gateway, "status")["order"] == .array([.string("submit")]))
    }

    @Test func aRefusedRetryLeavesTheOriginalShareUnconfirmed() async throws {
        let gateway = try await Pretend(whenBusy: "defer-submit")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        await roster.readCommands()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        var outcomes: [Bool] = []
        let review = ShareReview(begin: {}, finish: { outcomes.append($0) })
        try #require(chat.acceptShare("/help", files: [], review: review))
        chat.submit(to: bot, through: roster)
        await chat.settled()
        chat.draft += " refuse this message"
        chat.submit(to: bot, through: roster)
        await chat.settled()
        #expect(chat.notes.isEmpty)
        #expect(chat.draft == "/help refuse this message")
        #expect(chat.shareReview === review)
        #expect(outcomes.isEmpty)
        #expect(try await request(gateway, "status")["order"] == .array([.string("submit"), .string("submit")]))
    }

    @Test func draftingWithoutAGatewayPreservesTheTranscriptAndFiles() async throws {
        let gateway = try await Pretend()
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        let cached = chat.items
        try #require(!cached.isEmpty)
        gateway.process.terminate()
        gateway.process.waitUntilExit()
        let file = PickedFile(name: "draft.txt", data: Data([1]), type: "text/plain", isPicture: false)
        try #require(chat.acceptShare(" Offline draft ", files: [file]))
        try #require(chat.send(to: bot, through: roster))
        chat.draft = "Keep this too"
        chat.leave()
        await chat.settled()
        await chat.load(bot, from: roster)
        #expect(chat.phase == .loaded)
        #expect(chat.items == cached)
        #expect(chat.draft == " Offline draft \nKeep this too")
        #expect(chat.attachments == [file])
        #expect(chat.sendProblem != nil)
    }
}
