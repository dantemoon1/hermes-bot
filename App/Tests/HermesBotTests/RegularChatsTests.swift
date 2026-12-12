import Foundation
import HermesKit
import Testing
@testable import HermesBot
@testable import HermesBotCore
import PretendGateway

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct RegularChatsTests {
    private func ephemeralDefaults() -> (suite: String, defaults: UserDefaults) {
        let suite = "RegularChatsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (suite, defaults)
    }

    private func settled(_ chat: ChatModel, within seconds: Double = 20) async throws {
        let deadline = Date.now.addingTimeInterval(seconds)
        while chat.isWorking {
            try #require(Date.now < deadline, "Chat remained working past \(seconds)s")
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func texts(_ chat: ChatModel) -> [String] {
        chat.items.compactMap { item in
            switch item {
            case .user(_, let text), .bot(_, let text): text
            default: nil
            }
        }
    }

    @Test func dateGroupingBucketsChatsCleanly() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_796_300_000) // Fixed UTC instant
        let startToday = calendar.startOfDay(for: now)

        let pinned = RegularChat(id: "pinned", title: "Pinned", lastActive: startToday.addingTimeInterval(-20 * 86400), isPinned: true)
        let today = RegularChat(id: "today", title: "Today", lastActive: startToday.addingTimeInterval(3600))
        let yesterday = RegularChat(id: "yesterday", title: "Yesterday", lastActive: startToday.addingTimeInterval(-3600))
        let prev7 = RegularChat(id: "week", title: "This week", lastActive: startToday.addingTimeInterval(-3 * 86400))
        let older = RegularChat(id: "older", title: "Old", lastActive: startToday.addingTimeInterval(-14 * 86400))

        let sections = ChatDateGroup.sections(for: [older, prev7, yesterday, today, pinned], now: now, calendar: calendar)
        #expect(sections.map(\.group) == [.pinned, .today, .yesterday, .previous7Days, .older])
        #expect(sections[0].chats.map(\.id) == ["pinned"])
        #expect(sections[1].chats.map(\.id) == ["today"])
        #expect(sections[2].chats.map(\.id) == ["yesterday"])
        #expect(sections[3].chats.map(\.id) == ["week"])
        #expect(sections[4].chats.map(\.id) == ["older"])

        let withAttention = ChatDateGroup.sections(
            for: [older, prev7, yesterday, today, pinned],
            pinned: \.isPinned,
            needsAttention: { $0.id == "week" },
            now: now,
            calendar: calendar
        )
        #expect(withAttention.map(\.group) == [.needsAttention, .pinned, .today, .yesterday, .older])
        #expect(withAttention[0].chats.map(\.id) == ["week"])
    }

    @Test func duplicatePreviewSuppressionAndSlashCopyWorkCorrectly() {
        #expect(RosterModel.hidesDuplicatePreview(title: "New Chat", preview: ""))
        #expect(RosterModel.hidesDuplicatePreview(title: "Quick check", preview: "Quick check"))
        #expect(RosterModel.hidesDuplicatePreview(
            title: "Can you inspect the release build script and sign check…",
            preview: "Can you inspect the release build script and sign check before we push the tag?"
        ))
        #expect(!RosterModel.hidesDuplicatePreview(
            title: "Release checklist",
            preview: "Everything verified and signed."
        ))

        let modelCmd = SlashCommand.all.first { $0.name == "model" }
        #expect(modelCmd?.about(isRegular: false) == "Switch this bot's model")
        #expect(modelCmd?.about(isRegular: true) == "Switch this chat's model")
    }

    @Test func appModePersistsAndTargetsKeepDisjointKeys() async throws {
        let pretend = try await Pretend()
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        #expect(first.appMode == .bots)
        first.appMode = .chats
        #expect(defaults.string(forKey: AppMode.storageKey) == "chats")

        let second = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        #expect(second.appMode == .chats)

        let bot = try JSONDecoder().decode(
            Bot.self,
            from: Data(#"{"name":"default","is_default":true,"model":"orbit-mini","provider":"northwind"}"#.utf8)
        )
        let reg = RegularChat(id: "default", title: "Same ID")
        let botTarget = ChatTarget(bot)
        let regTarget = ChatTarget(reg)
        let draftTarget = ChatTarget.draft()

        #expect(botTarget.key == "default")
        #expect(regTarget.key == "chat:default")
        #expect(draftTarget.key == ChatTarget.draftKey)
        #expect(Set([botTarget.key, regTarget.key, draftTarget.key]).count == 3)
        #expect(regTarget.speakerTitle == "Hermes")
        #expect(draftTarget.speakerTitle == "Hermes")
    }

    @Test func attentionAndUnreadNavigationWorkPerMode() async throws {
        let pretend = try await Pretend()
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        _ = await roster.refreshRegularChats()

        // Seeded regular chat `reg-today` starts unread.
        #expect(roster.chatsNeedAttention)
        roster.appMode = .chats
        // First item is `reg-pinned`; `reg-today` is unread so View Unread is enabled.
        #expect(roster.chatSelection == .chat("reg-pinned"))
        #expect(roster.canSelectUnreadInCurrentMode())

        roster.isLookedAt = false
        roster.selectNextUnreadInCurrentMode()
        #expect(roster.chatSelection == .chat("reg-today"))

        // Looked at, but its messages are not on screen yet: it is not counted as read.
        roster.isLookedAt = true
        try await Task.sleep(for: .milliseconds(300))
        #expect(roster.chatsNeedAttention)

        // Once its history is on screen, auto-read clears its dot.
        let today = try #require(roster.selectedRegularChat)
        await roster.chat(for: ChatTarget(today)).load(ChatTarget(today), from: roster)
        let deadline = Date.now.addingTimeInterval(5)
        while roster.chatsNeedAttention, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(!roster.chatsNeedAttention)
    }

    @Test func draftNewChatPromotesInPlaceAndAvoidsDuplicates() async throws {
        let pretend = try await Pretend()
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        _ = await roster.refreshRegularChats()
        let countBefore = roster.regularChats.count

        // Opening New Chat shows an instant blank draft without creating a session yet.
        roster.startNewRegularChat()
        #expect(roster.appMode == .chats)
        #expect(roster.chatSelection == .draft)
        #expect(roster.currentTarget == .draft())
        #expect(roster.regularChats.count == countBefore)

        _ = await roster.setModel(ModelChoice(provider: "northwind", model: "orbit-pro"), for: .draft())
        _ = await roster.setReasoning(.high, for: .draft())

        let draftChat = roster.chat(for: .draft())
        await draftChat.load(.draft(), from: roster)
        #expect(draftChat.phase == .loaded)
        let originalViewID = draftChat.viewID
        #expect(roster.regularChat(holding: draftChat) == nil)

        draftChat.draft = "quick hello draft"
        #expect(draftChat.send(to: .draft(), through: roster))

        let promoteDeadline = Date.now.addingTimeInterval(15)
        while roster.chatSelection == .draft {
            try #require(Date.now < promoteDeadline)
            try await Task.sleep(for: .milliseconds(20))
        }

        guard case .chat(let promotedID) = roster.chatSelection else {
            Issue.record("Expected draft chat to promote into a persisted chat selection")
            return
        }
        let promotedTarget = try #require(roster.currentTarget)
        let promotedChat = roster.chat(for: promotedTarget)
        #expect(promotedChat.viewID == originalViewID)
        // The phone keeps the draft's screen by its model, and finds the chat it became by it.
        #expect(roster.regularChat(holding: draftChat)?.id == promotedID)

        try await settled(promotedChat)
        #expect(texts(promotedChat).contains("quick hello draft"))
        #expect(texts(promotedChat).last?.contains("everything arrived") == true)
        // What is new in an unread chat begins with the answer to the person's last message,
        // and the tool line that leads to it.
        await promotedChat.load(promotedTarget, from: roster)
        let lastTurn = try #require(promotedChat.items.lastIndex { if case .user = $0 { true } else { false } })
        let answer = try #require(promotedChat.items[lastTurn...].firstIndex { if case .bot = $0 { true } else { false } })
        #expect(answer == lastTurn + 2)
        #expect(promotedChat.firstSaidSinceLastTurn() == promotedChat.items[lastTurn + 1].id)

        _ = await roster.refreshRegularChats()
        #expect(roster.regularChats.count == countBefore + 1)
        #expect(roster.regularChats.filter { $0.id == promotedID }.count == 1)
    }

    @Test func sidebarMutationsRenamePinUnreadBranchArchiveDelete() async throws {
        let pretend = try await Pretend()
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        _ = await roster.refreshRegularChats()
        roster.appMode = .chats

        let today = try #require(roster.regularChats.first { $0.id == "reg-today" })
        #expect(await roster.renameRegularChat(today, to: "Renamed checklist") == nil)
        #expect(roster.regularChats.first { $0.id == "reg-today" }?.title == "Renamed checklist")

        #expect(await roster.pinRegularChat(today, true) == nil)
        #expect(roster.regularSections.first?.group == .pinned)
        #expect(roster.regularSections.first?.chats.contains { $0.id == "reg-today" } == true)

        #expect(await roster.markRegularChat(today, unread: true) == nil)
        #expect(roster.showsDot(for: try #require(roster.regularChats.first { $0.id == "reg-today" })))

        #expect(await roster.branchRegularChat(today) == nil)
        guard case .chat(let branchedID) = roster.chatSelection else {
            Issue.record("Branching should select the new branched chat")
            return
        }
        #expect(branchedID != "reg-today")

        let older = try #require(roster.regularChats.first { $0.id == "reg-older" })
        #expect(await roster.archiveRegularChat(older) == nil)
        #expect(!roster.regularChats.contains { $0.id == "reg-older" })

        let branched = try #require(roster.regularChats.first { $0.id == branchedID })
        #expect(await roster.deleteRegularChat(branched) == nil)
        #expect(!roster.regularChats.contains { $0.id == branchedID })
        #expect(roster.chatSelection != .chat(branchedID))
    }

    @Test func unifiedPaletteSearchesBotsLocalChatsAndServerHits() {
        let bots = [
            Palette.Entry(id: "default", title: "Hermes", preview: "Anytime."),
            Palette.Entry(id: "garden", title: "Garden", preview: "Tomato planting."),
        ]
        let chats = [
            Palette.Entry(id: "reg-today", title: "Release checklist", preview: "Appcast signing"),
            Palette.Entry(id: "reg-older", title: "Old migration script", preview: "Schema v4"),
        ]
        let hits = [
            ChatSearchResult(id: "reg-remote", title: "Older FTS Hit", snippet: "Matched notarization token", lastActive: nil, source: "gui", model: nil),
        ]
        let offer = Palette.Offer(mode: .chats, hasRegularChat: true, canMutateChat: true, canUseChats: true)
        let result = Palette.search(for: "notarization", bots: bots, chats: chats, serverHits: hits, mode: .chats, offer: offer)
        #expect(result.chats == [.chat("reg-remote")])

        let emptyQuery = Palette.search(for: "", bots: bots, chats: chats, serverHits: hits, mode: .chats, offer: offer)
        #expect(emptyQuery.bots == [.bot("default"), .bot("garden")])
        #expect(emptyQuery.chats == [.chat("reg-today"), .chat("reg-older")])
        #expect(emptyQuery.actions.contains(.newChat))
        #expect(emptyQuery.actions.contains(.switchMode(.bots)))

        let manyChats = (1...15).map {
            Palette.Entry(id: "c\($0)", title: "Chat \($0)", preview: "topic")
        }
        let cappedEmpty = Palette.search(for: "", bots: bots, chats: manyChats, serverHits: [], mode: .chats, offer: offer)
        #expect(cappedEmpty.chats.count == Palette.emptyChatLimit)
        #expect(cappedEmpty.chats == (1...5).map { .chat("c\($0)") })

        let cappedQuery = Palette.search(for: "topic", bots: bots, chats: manyChats, serverHits: hits, mode: .chats, offer: offer)
        #expect(cappedQuery.chats.count == Palette.queryChatLimit)
        #expect(cappedQuery.chats == (1...10).map { .chat("c\($0)") })
    }

    @Test func aChatMarkedUnreadWhileShowingKeepsItsMarkUntilTurnedToAgain() async throws {
        let pretend = try await Pretend()
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        _ = await roster.refreshRegularChats()
        roster.appMode = .chats
        roster.chatSelection = .chat("reg-older")
        let older = try #require(roster.regularChats.first { $0.id == "reg-older" })
        let chat = roster.chat(for: ChatTarget(older))
        await chat.load(ChatTarget(older), from: roster)

        #expect(await roster.markRegularChat(older, unread: true) == nil)
        #expect(roster.regularState.keptUnread.contains("reg-older"))
        // Being on screen does not take the mark off again.
        roster.catchUpRegularShowing()
        try await Task.sleep(for: .milliseconds(400))
        _ = await roster.refreshRegularChats()
        #expect(roster.regularChats.first { $0.id == "reg-older" }?.isUnread == true)

        // Turned away and back: it has been looked at.
        roster.chatSelection = .chat("reg-today")
        #expect(roster.regularState.keptUnread.isEmpty)
    }

    /// An unread chat counts as read the moment it is turned to, and its NEW line still shows.
    @Test func anUnreadChatsNewLineOutlastsItsBeingRead() async throws {
        let pretend = try await Pretend()
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        _ = await roster.refreshRegularChats()
        roster.appMode = .chats
        roster.chatSelection = .chat("reg-older")
        let today = ChatTarget(try #require(roster.regularChats.first { $0.id == "reg-today" }))
        #expect(today.regular?.isUnread == true)
        // Not yet open here, it says for itself.
        #expect(roster.readMarkWhenShown(today) == .lastTurn)
        let chat = roster.chat(for: today)
        roster.chatSelection = .chat("reg-today")
        #expect(roster.readMarkWhenShown(today) == .lastTurn)
        await chat.load(today, from: roster)
        #expect(chat.firstSaid(since: roster.readMarkWhenShown(today)) == chat.firstSaidSinceLastTurn())
        #expect(chat.firstSaidSinceLastTurn() != nil)
        let deadline = Date.now.addingTimeInterval(10)
        while roster.regularChats.first(where: { $0.id == "reg-today" })?.isUnread == true {
            try #require(Date.now < deadline, "Still unread")
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(roster.readMarkWhenShown(today) == .lastTurn)
        // Left and turned to again, nothing in it is new.
        chat.leave()
        roster.chatSelection = .chat("reg-older")
        roster.chatSelection = .chat("reg-today")
        #expect(roster.readMarkWhenShown(today) == .all)
    }

    @Test func aChatsModelKeepsTheProviderItWasSavedOn() async throws {
        let pretend = try await Pretend()
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        _ = await roster.refreshRegularChats()
        let regChat = try #require(roster.regularChats.first { $0.id == "reg-today" })
        #expect(await roster.setModel(ModelChoice(provider: "lumen", model: "lumen-6"), for: ChatTarget(regChat)) == .saved)
        #expect(roster.regularState.modelSaved["reg-today"] == ModelChoice(provider: "lumen", model: "lumen-6"))
        // The gateway's list says which provider serves the chat.
        #expect(roster.regularChats.first { $0.id == "reg-today" }?.provider == "lumen")
    }

    @Test func perChatSettingsLeaveDefaultBotUnchanged() async throws {
        let pretend = try await Pretend()
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        _ = await roster.refreshRegularChats()

        let regChat = try #require(roster.regularChats.first { $0.id == "reg-today" })
        let target = ChatTarget(regChat)
        #expect(await roster.setModel(ModelChoice(provider: "lumen", model: "lumen-6"), for: target) == .saved)
        #expect(await roster.setReasoning(.high, for: target) == nil)
        #expect(await roster.reasoning(of: target) == .high)

        let mainBot = try #require(roster.mainBot)
        #expect(mainBot.model == "orbit-mini")
        #expect(await roster.reasoning(of: ChatTarget(mainBot)) == .medium)
    }

    @Test func regularSlashExtrasStaySeparateFromBotCatalog() {
        let botOffered = Set(SlashCommand.all.map(\.name))
        #expect(SlashCommand.matching("/new", offered: botOffered.union(["new"])) == nil)
        #expect(SlashCommand.matching("/new", offered: botOffered.union(["new", "branch"]), includeRegularExtras: true)?.map(\.name) == ["new"])
        #expect(SlashCommand.parse("/branch", offered: botOffered.union(["branch"]), includeRegularExtras: true)?.command.name == "branch")
    }

    @Test func unsupportedGatewayLeavesBotsWorking() async throws {
        let pretend = try await Pretend(whenBusy: "no-sessions")
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        let ok = await roster.refreshRegularChats()

        #expect(!ok)
        #expect(roster.regularChatsPhase == .unsupported)
        #expect(roster.phase == .loaded)
        #expect(!roster.bots.isEmpty)
    }

    @Test func aSearchHitTheSidebarDoesNotListStillOpens() async throws {
        let pretend = try await Pretend()
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        _ = await roster.refreshRegularChats()

        // A chat the gateway holds that the sidebar's reading did not bring: as one past its reach.
        roster.regularState.chats.removeAll { $0.id == "reg-older" }
        roster.regularState.searchResults = [
            ChatSearchResult(id: "reg-older", title: "Old notes", snippet: "found here", lastActive: nil, source: "gui", model: nil)
        ]
        roster.openSearchHit("reg-older")
        #expect(roster.appMode == .chats)
        #expect(roster.selectedRegularChat?.id == "reg-older")
        #expect(roster.currentTarget != nil)

        // It stays open over the next reading of the sidebar, and is not listed twice.
        _ = await roster.refreshRegularChats()
        #expect(roster.selectedRegularChat?.id == "reg-older")
        #expect(roster.regularChats.filter { $0.id == "reg-older" }.count == 1)
        // The reading reached it this time; it is kept all the same, as the gateway has it,
        // so others pushing it out of the newest again do not close it.
        #expect(roster.regularState.openedFromSearch["reg-older"]?.title == roster.regularChats.first { $0.id == "reg-older" }?.title)
        #expect(roster.regularState.openedFromSearch["reg-older"] != nil)
    }

    @Test func aGatewayThatWillNotWriteABotsModelStillOffersAChats() async throws {
        let pretend = try await Pretend(whenBusy: "no-edits")
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        _ = await roster.refreshRegularChats()
        let main = try #require(roster.mainBot)
        _ = await roster.setModel(ModelChoice(provider: "lumen", model: "lumen-6"), for: main)
        #expect(roster.cannotPickModel)
        // The chats' own picker goes by the chats' own word.
        let regChat = try #require(roster.regularChats.first { $0.id == "reg-today" })
        #expect(!roster.regularState.cannotPickModel)
        #expect(await roster.modelOptions(for: ChatTarget(regChat)) != nil)
    }

    @Test func aRegularChatCannotTakeTheBotChatName() async throws {
        let pretend = try await Pretend()
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        _ = await roster.refreshRegularChats()
        let chat = try #require(roster.regularChats.first { $0.id == "reg-today" })

        let refusal = await roster.renameRegularChat(chat, to: " Bot Chat ")
        #expect(refusal != nil)
        _ = await roster.refreshRegularChats()
        #expect(roster.regularChats.first { $0.id == "reg-today" }?.title == chat.title)
    }

    @Test func turningAwayWhileADraftIsMadeStaysAway() async throws {
        let pretend = try await Pretend()
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        _ = await roster.refreshRegularChats()
        let client = try await roster.liveClient()

        roster.startNewRegularChat()
        let open = try await client.startRegularChat()
        // The person turned to another chat before the gateway answered.
        roster.chatSelection = .chat("reg-pinned")
        let created = roster.promoteDraftChat(to: open, client: client, firstPrompt: "Plan the week", modelLabel: nil)
        #expect(roster.chatSelection == .chat("reg-pinned"))
        #expect(roster.regularChats.contains { $0.id == created.id })
    }

    @Test func aQuestionWaitingInARegularChatIsShownWhenItIsOpened() async throws {
        let pretend = try await Pretend()
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        _ = await roster.refreshRegularChats()
        let client = try await roster.liveClient()
        let chat = try #require(roster.regularChats.first { $0.id == "reg-today" })
        let target = ChatTarget(chat)
        _ = roster.chat(for: target)

        // Opened with a question already waiting in it, as the gateway's snapshot gives one.
        let question = BotQuestion(
            id: "srq-regular-1", sessionID: "live-reg-today", route: .request(.string("srq-regular-1")),
            kind: .sudo(command: "sudo make install")
        )
        roster.chatOpened(LiveChat(sessionID: "live-reg-today", storedID: "reg-today", waiting: [question]), of: target, on: client)
        #expect(roster.isWaiting(for: chat))
        #expect(roster.regularSections.first?.group == .needsAttention)
        // And it is this chat's, not the main bot's, though both are on the default profile.
        let main = try #require(roster.mainBot)
        #expect(!roster.isWaiting(main))
    }

    @Test func aQuestionAskedInARegularChatNotOpenedHereIsFoundAndNeverDeclined() async throws {
        let pretend = try await Pretend()
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        _ = await roster.refreshRegularChats()
        roster.unclaimedWait = .milliseconds(300)
        let chat = try #require(roster.regularChats.first { $0.id == "reg-yesterday" })
        let main = try #require(roster.mainBot)

        // Asked in a regular chat this app has never opened, as a turn begun elsewhere would.
        var request = URLRequest(url: URL(string: "http://\(pretend.address)/api/ask?chat=reg-yesterday&kind=approve&push=1")!)
        request.setValue("demo", forHTTPHeaderField: "X-Hermes-Session-Token")
        let (_, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)

        let deadline = Date.now.addingTimeInterval(10)
        while !roster.isWaiting(for: chat), Date.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        #expect(roster.isWaiting(for: chat))
        // Well past the wait after which an unclaimed question is turned away: it was claimed.
        try await Task.sleep(for: .milliseconds(700))
        #expect(roster.isWaiting(for: chat))
        #expect(roster.regularSections.first?.group == .needsAttention)
        #expect(roster.chatsNeedAttention)
        // The main bot's own chat, on the same profile, is not the one waiting.
        #expect(!roster.isWaiting(main))
    }

    @Test func aQuestionAskedWhileTheConnectionWasAwayIsFoundOnTheNext() async throws {
        let pretend = try await Pretend()
        let (suite, defaults) = ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        _ = await roster.refreshRegularChats()
        let chat = try #require(roster.regularChats.first { $0.id == "reg-yesterday" })
        let client = try await roster.liveClient()

        // The connection goes, and a turn begun elsewhere asks in a regular chat meanwhile:
        // its question reaches no one.
        var drop = URLRequest(url: URL(string: "http://\(pretend.address)/api/drop")!)
        drop.setValue("demo", forHTTPHeaderField: "X-Hermes-Session-Token")
        _ = try await URLSession.shared.data(for: drop)
        var request = URLRequest(url: URL(string: "http://\(pretend.address)/api/ask?chat=reg-yesterday&kind=approve")!)
        request.setValue("demo", forHTTPHeaderField: "X-Hermes-Session-Token")
        let (_, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)

        var next = client
        let deadline = Date.now.addingTimeInterval(20)
        while next === client {
            try #require(Date.now < deadline, "No new connection")
            try await Task.sleep(for: .milliseconds(100))
            next = (try? await roster.liveClient()) ?? client
        }
        while !roster.isWaiting(for: chat), Date.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        #expect(roster.isWaiting(for: chat))
    }
}
