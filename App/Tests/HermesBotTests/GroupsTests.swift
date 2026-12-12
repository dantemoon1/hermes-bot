import Foundation
import HermesBotUI
import HermesKit
import Testing
@testable import HermesBot
@testable import HermesBotCore
import PretendGateway

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct GroupsTests {
    private func until(_ what: String, _ done: () -> Bool) async {
        for _ in 0..<200 {
            if done() { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Timed out waiting for \(what)")
    }

    private func loaded(_ mode: String = "groups", alerts: WaitingAlerts = .silent()) async throws -> (Pretend, RosterModel, UserDefaults, String) {
        let pretend = try await Pretend(whenBusy: mode)
        let suite = "GroupsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let roster = RosterModel(gateway: (pretend.address, "demo"), alerts: alerts, modeDefaults: defaults)
        await roster.load()
        return (pretend, roster, defaults, suite)
    }

    @Test func aGatewayWithoutGroupChatsOffersNone() async throws {
        let (pretend, roster, defaults, suite) = try await loaded("interrupt")
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the gateway to say it has none") { roster.groupState.phase == .unsupported }
        #expect(!roster.offersGroups)
        #expect(roster.groups.isEmpty)
    }

    @Test func groupsAreListedAndOneIsShownInPlaceOfABotsChat() async throws {
        let (pretend, roster, defaults, suite) = try await loaded()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        // Seen for the first time, a group is read as far as it went.
        #expect(!roster.showsDot(for: weekend))
        #expect(roster.memberNames(of: weekend).contains("Garden"))

        roster.show(weekend)
        #expect(roster.showingGroup?.id == "room-weekend")
        #expect(!roster.botIsLookedAt)
        let room = roster.room(for: weekend)
        await until("its log") { room.phase == .loaded && room.items.count >= 4 }
        #expect(roster.rowPreview(for: weekend).hasPrefix("Trips: ") || roster.rowPreview(for: weekend).contains(": "))

        // Turning to a bot puts the group away.
        roster.selectedID = roster.bots.last?.id
        #expect(roster.showingGroup == nil)
        #expect(roster.botIsLookedAt)
    }

    @Test func whatIsSaidInAGroupIsAnsweredAndAGroupNotShowingGetsItsDot() async throws {
        let (pretend, roster, defaults, suite) = try await loaded()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        let room = roster.room(for: weekend)
        await until("its log") { room.phase == .loaded }
        let before = room.items.count

        room.draft = "@garden what needs doing before we go?"
        roster.send(in: weekend)
        #expect(room.draft.isEmpty)
        await until("Garden's answer") {
            room.items.count >= before + 2 && !room.status.isWorking
        }
        guard case .member(_, let member, _, _, _)? = room.items.last else {
            Issue.record("The last thing said should be a bot's")
            return
        }
        #expect(member == "garden")
        // On screen and in front, it is read as far as it goes.
        #expect(!roster.showsDot(for: try #require(roster.groups.first { $0.id == "room-weekend" })))

        // Said while a bot's chat is showing instead, it is unread, and the mode's dot follows.
        roster.selectedID = roster.mainBot?.id
        let client = try await roster.liveClient()
        _ = try await client.say("@trips and the trains?", inGroup: "room-weekend", eventID: "from-elsewhere")
        await until("the dot") { roster.groups.first { $0.id == "room-weekend" }.map(roster.showsDot(for:)) == true }
        #expect(roster.groupsNeedAttention)
        #expect(roster.botsNeedAttention)
        #expect(roster.canSelectUnreadInCurrentMode())
        // View Unread steps to it, and looking takes the dot off.
        await until("the bots to finish") { !(roster.groupState.rooms["room-weekend"]?.status.isWorking ?? true) }
        roster.selectNextUnreadInCurrentMode()
        #expect(roster.showingGroup?.id == "room-weekend")
        await until("the dot to go") { roster.groups.first { $0.id == "room-weekend" }.map(roster.showsDot(for:)) == false }
    }

    /// A group's NEW line goes by how far it was read when turned to, or when its screen went.
    @Test func whatIsNewInAGroupIsWhatCameSinceItWasLastOnScreen() async throws {
        let (pretend, roster, defaults, suite) = try await loaded()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        let room = roster.room(for: weekend)
        await until("its log") { room.phase == .loaded }
        let read = try #require(roster.readMarkWhenShown(weekend))
        #expect(room.firstSaid(after: read) == nil)
        room.draft = "@garden what needs doing before we go?"
        roster.send(in: weekend)
        await until("Garden's answer") { room.firstSaid(after: read) != nil && !room.status.isWorking }
        // Read as it came, and gone from the screen: none of it is new when it is back.
        roster.leftScreen(weekend)
        let now = try #require(roster.readMarkWhenShown(weekend))
        #expect(now > read)
        #expect(room.firstSaid(after: now) == nil)

        func isUnread() throws -> Bool { try roster.isUnread(#require(roster.groups.first { $0.id == "room-weekend" })) }
        // Said while Chats were showing: new when the group is back, and read by being so.
        roster.appMode = .chats
        room.draft = "@garden and after that?"
        roster.send(in: weekend)
        await until("Garden's second answer") { room.firstSaid(after: now) != nil && !room.status.isWorking }
        await until("it is unread") { roster.groups.first { $0.id == "room-weekend" }.map(roster.isUnread) == true }
        // Passed over on the way to a bot, it is not seen.
        roster.appMode = .bots
        roster.selectedID = roster.bots.last?.id
        #expect(try isUnread())
        roster.show(weekend)
        #expect(roster.readMarkWhenShown(weekend) == now)
        roster.selectedID = roster.bots.first?.id
        #expect(roster.showingGroup == nil)
        #expect(try !isUnread())

        // Turned to from Chats: how far it was read is noted before it counts as read.
        roster.appMode = .chats
        let third = room.lastSeq
        room.draft = "@garden and last of all?"
        roster.send(in: weekend)
        await until("Garden's third answer") { room.firstSaid(after: third) != nil && !room.status.isWorking }
        roster.show(weekend)
        #expect(roster.readMarkWhenShown(weekend) == third)

        // Marked unread while it shows, then come back to from Chats: looked past.
        roster.mark(weekend, unread: true)
        #expect(try isUnread())
        roster.appMode = .chats
        #expect(try isUnread())
        roster.appMode = .bots
        roster.groupBackInSight()
        roster.selectedID = roster.bots.first?.id
        #expect(try !isUnread())
    }

    @Test func aBotAskingLeaveInAGroupIsAnsweredAndToldOfOnce() async throws {
        var posted: [WaitingAlerts.Notice] = []
        var removed: [String] = []
        let alerts = WaitingAlerts(post: { posted.append($0) }, remove: { removed += $0 }, bounce: { 1 }, cancelBounce: { _ in })
        let (pretend, roster, defaults, suite) = try await loaded(alerts: alerts)
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        let room = roster.room(for: weekend)
        await until("its log") { room.phase == .loaded }

        roster.isLookedAt = false
        room.draft = "@garden ask me approve clearing the old plans"
        roster.send(in: weekend)
        await until("the approval") { !room.status.approvals.isEmpty }
        let approval = try #require(room.status.approvals.first)
        #expect(approval.command == "rm -rf ~/garden/old-plans")
        #expect(roster.isWaiting(weekend))
        #expect(roster.showsDot(for: weekend))
        #expect(roster.rowPreview(for: weekend) == "Waiting for approval")
        // Told of outside the app, once, in the app's own words and never the command.
        await until("the notice") { posted.count == 1 }
        #expect(posted.first?.botTitle == "Weekend plans")
        #expect(posted.first?.body == "Waiting for approval")
        #expect(posted.first?.botID == RosterModel.groupKey("room-weekend"))

        roster.isLookedAt = true
        roster.answer(approval, in: weekend, allow: true)
        await until("the answer to settle") { room.status.approvals.isEmpty && room.answering.isEmpty }
        await until("the bots to finish") { !room.status.isWorking }
        #expect(posted.count == 1)
        #expect(!roster.isWaiting(weekend))
    }

    @Test func anApprovalSettledElsewhereTakesItsNoticeAway() async throws {
        let spy = WaitingTests.AlertSpy()
        let (pretend, roster, defaults, suite) = try await loaded(alerts: spy.alerts)
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        // Not opened here, and the window behind: the group is found waiting all the same.
        roster.isLookedAt = false
        let client = try await roster.liveClient()
        _ = try await client.say("@garden ask me approve clearing the old plans", inGroup: "room-weekend", eventID: "elsewhere-1")
        await until("the notice") { spy.posted.count == 1 }
        let notice = try #require(spy.posted.first)
        let approval = try #require(roster.groupState.rooms["room-weekend"]?.status.approvals.first)
        // Answered from another app while this one stays behind.
        try await client.answer(approval, inGroup: "room-weekend", allow: false)
        await until("the notice to go") { spy.removedIDs.contains(notice.id) }
        #expect(!roster.isWaiting(weekend))
        #expect(spy.posted.count == 1)
    }

    @Test func aGroupAlreadyWaitingWhenTheAppStartsIsFound() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        // Asked before this app connects, by another.
        let other = GatewayClient(endpoint: try #require(GatewayEndpoint(pretend.address)), token: "demo")
        await other.connect()
        _ = try await other.say("@garden ask me approve clearing the old plans", inGroup: "room-weekend", eventID: "before-1")
        for _ in 0..<100 {
            if try await !other.groupState("room-weekend").status.approvals.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let suite = "GroupsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        await until("the waiting group's dot") { roster.groups.first { $0.id == "room-weekend" }.map(roster.isWaiting) == true }
        #expect(roster.groupsNeedAttention)
        await other.disconnect()
    }

    @Test func leaveIsGivenOnlyForWhatCanBeRead() async throws {
        let (pretend, roster, defaults, suite) = try await loaded()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        let room = roster.room(for: weekend)
        await until("its log") { room.phase == .loaded }

        // A tool's label names no command: its description is what is asked, and may be allowed.
        room.draft = "@garden ask me approve with a label"
        roster.send(in: weekend)
        await until("the approval") { !room.status.approvals.isEmpty }
        var approval = try #require(room.status.approvals.first)
        #expect(approval.command.isEmpty)
        #expect(approval.description == "Write notes/plan.md in the garden folder")
        #expect(approval.canAllow)
        roster.answer(approval, in: weekend, allow: true)
        await until("the bots to finish") { room.status.approvals.isEmpty && !room.status.isWorking && room.answering.isEmpty }

        // Nothing to read: Allow once is not offered, and asking for it does nothing.
        room.draft = "@garden ask me approve blind"
        roster.send(in: weekend)
        await until("the approval") { !room.status.approvals.isEmpty }
        approval = try #require(room.status.approvals.first)
        #expect(!approval.canAllow)
        roster.answer(approval, in: weekend, allow: true)
        #expect(room.answering.isEmpty)
        roster.answer(approval, in: weekend, allow: false)
        await until("the denial") { room.status.approvals.isEmpty && room.answering.isEmpty }
    }

    @Test func aLogThatComesInPagesIsReadToItsEnd() async throws {
        let pretend = try await Pretend(whenBusy: "groups-pages")
        // Something more is said first, so the log is longer than a few pages: one entry a page.
        let other = GatewayClient(endpoint: try #require(GatewayEndpoint(pretend.address)), token: "demo")
        await other.connect()
        _ = try await other.say("and what about the hens?", inGroup: "room-weekend", eventID: "more-1")
        var latest = 0
        for _ in 0..<200 {
            let state = try await other.groupState("room-weekend")
            latest = state.group?.latestSeq ?? 0
            if !state.status.isWorking, latest >= 9 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(latest >= 9)
        await other.disconnect()

        let suite = "GroupsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        await until("the groups") { roster.groups.count == 2 }
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        let room = roster.room(for: weekend)
        await until("its log") { room.phase == .loaded }
        // Every page of it, and read as far as that.
        #expect(room.lastSeq == latest)
        #expect(room.events.count == latest)
    }

    @Test func aReceiptDoesNotMoveThePlaceTheLogIsReadFrom() async throws {
        let room = GroupRoom(id: "g")
        func event(_ seq: Int, _ kind: String, _ text: String) -> GroupEvent {
            GroupEvent(seq: seq, id: "e\(seq)", kind: kind, actorKind: kind == "message.user" ? "user" : "member", actorID: "garden", payload: .object(["text": .string(text)]))
        }
        room.take([event(10, "message.member", "ten")])
        let id = room.queue("mine")
        // Another device said something at 11; ours landed at 12 and its receipt came first.
        room.set(id, .said(seq: 12))
        #expect(room.lastSeq == 10)
        #expect(room.items.last == .person(id: id, text: "mine", files: [], picked: [], going: .said(seq: 12)))
        room.take([event(11, "message.user", "theirs"), event(12, "message.user", "mine")])
        #expect(room.lastSeq == 12)
        #expect(room.sending.isEmpty)
        #expect(room.items.suffix(2) == [.person(id: "e11", text: "theirs", files: [], picked: [], going: nil), .person(id: "e12", text: "mine", files: [], picked: [], going: nil)])
    }

    @Test func aMessageThatGotNoAnswerIsKeptAndSaidOnce() async throws {
        let (pretend, roster, defaults, suite) = try await loaded()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        let room = roster.room(for: weekend)
        await until("its log") { room.phase == .loaded }

        // The gateway takes it and the connection goes before its answer does.
        room.draft = "@garden a lost receipt for the seed order"
        roster.send(in: weekend)
        #expect(room.draft.isEmpty)
        let id = try #require(room.sending.first?.id)
        // Whatever came of the asking again, it is in the log once and no longer waiting here.
        await until("it to be read back") {
            room.sending.isEmpty && room.events.filter { $0.kind == "message.user" && $0.text.contains("lost receipt") }.count == 1
        }
        // Its words were never put back in the box to be sent a second time.
        #expect(room.draft.isEmpty)
        let client = try await roster.liveClient()
        #expect(try await client.groupEvents("room-weekend").filter { $0.text.contains("lost receipt") }.count == 1)
        // It was asked again, and under the same id.
        let (data, _) = try await URLSession.shared.data(from: URL(string: "http://\(pretend.address)/api/status")!)
        let status = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((status["group_sends"] as? [String: Int])?.values.contains(2) == true)
    }

    @Test func aRefusalThatDoesNotSayWhetherItLandedNeverPutsTheWordsBackToBeSentTwice() async throws {
        let (pretend, roster, defaults, suite) = try await loaded()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        let room = roster.room(for: weekend)
        await until("its log") { room.phase == .loaded }

        // The gateway has it, and answers with an error that does not say so.
        room.draft = "@garden forward lost on the way"
        roster.send(in: weekend)
        await until("it to be found in the log") {
            room.sending.isEmpty && room.events.filter { $0.text.contains("forward lost") }.count == 1
        }
        #expect(room.draft.isEmpty)

        // One the gateway says it took nothing of is the person's to change and send again.
        room.draft = "@garden not taken at all"
        roster.send(in: weekend)
        await until("the words to come back") { room.draft == "@garden not taken at all" }
        #expect(room.sending.isEmpty)
        #expect(!room.events.contains { $0.text.contains("not taken") })
    }

    @Test func aMessageThatMayHaveLandedIsNeverPutBackInTheBoxByALaterRefusal() {
        let room = GroupRoom(id: "g")
        let id = room.queue("say it once")
        // A first try got no answer; asked again by hand, the gateway says it took nothing
        // of that try, which says nothing of the first.
        room.noteMayHaveLanded(id)
        room.set(id, .unsure)
        #expect(room.outgoing(id)?.mayHaveLanded == true)
        // `deliver` starts from what is known of every try: this one is never refused back.
        room.set(id, .sending)
        #expect(room.outgoing(id)?.mayHaveLanded == true)
        #expect(room.draft.isEmpty)
    }

    @Test func aRequestThatOffersOnlyDenyIsNotAllowed() async throws {
        let (pretend, roster, defaults, suite) = try await loaded()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        let room = roster.room(for: weekend)
        await until("its log") { room.phase == .loaded }
        room.draft = "@garden ask me approve, deny only"
        roster.send(in: weekend)
        await until("the approval") { !room.status.approvals.isEmpty }
        let approval = try #require(room.status.approvals.first)
        #expect(!approval.command.isEmpty)
        #expect(!approval.offersOnce)
        #expect(!approval.canAllow)
        #expect(approval.offersDeny)
        roster.answer(approval, in: weekend, allow: true)
        #expect(room.answering.isEmpty)
        roster.answer(approval, in: weekend, allow: false)
        await until("the denial") { room.status.approvals.isEmpty && room.answering.isEmpty }
    }

    @Test func aSeatsNameIsShownAsTextFromOutsideIs() async throws {
        let (pretend, roster, defaults, suite) = try await loaded()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        // A bot of another gateway, named to turn the line round and break it.
        let seat = GroupMember(id: "peer", profile: "not-here", handle: "peer", displayName: "Garden\u{202E}\nsays")
        let name = roster.name(of: seat)
        #expect(!name.contains("\u{202E}"))
        #expect(!name.contains("\n"))
        #expect(name.contains("U+202E"))
    }

    @Test func aGroupIsReadByTheClockWhereTheGatewayDoesNotSayItMoved() async throws {
        let (pretend, roster, defaults, suite) = try await loaded("groups-unheard")
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        // The roster is read afresh, as by Try Again: the clock goes on for the new load.
        await roster.load()
        await until("the clock for this load") { roster.groupState.tickingLoad == roster.loadCount && roster.groupState.ticking != nil }
        await until("the groups again") { roster.groups.count == 2 }
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        let room = roster.room(for: weekend)
        await until("its log") { room.phase == .loaded }
        #expect(!room.status.tellsOfChanges)
        let before = room.events.count
        room.draft = "@garden what needs doing?"
        roster.send(in: weekend)
        // No word comes that the bot answered: it is found all the same.
        for _ in 0..<300 {
            if room.events.contains(where: { $0.seq > before && $0.kind == "message.member" }), !room.status.isWorking { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(room.events.contains { $0.seq > before && $0.kind == "message.member" })
        #expect(!room.status.isWorking)
    }

    @Test func aMessageThatGotNoAnswerGoesWhenTheLogShowsItsThread() {
        let room = GroupRoom(id: "g")
        let id = room.queue("the same words")
        room.set(id, .unsure)
        // The same words from the person, said another way: not this message.
        room.take([GroupEvent(seq: 1, id: "a", kind: "message.user", actorKind: "user", actorID: "desktop",
                              payload: .object(["text": .string("the same words"), "thread_id": .string("another")]))])
        #expect(room.outgoing(id)?.going == .unsure)
        // The thread it opened is in the log: it was said.
        room.take([GroupEvent(seq: 2, id: "b", kind: "message.user", actorKind: "user", actorID: "desktop",
                              payload: .object(["text": .string("the same words"), "thread_id": .string(id)]))])
        #expect(room.sending.isEmpty)
    }

    @Test func searchSaysGroupWhereAGroupShows() {
        var offer = Palette.Offer()
        #expect(Palette.title(of: .rename, offer: offer) == "Rename Bot")
        offer.showsGroup = true
        #expect(Palette.title(of: .rename, offer: offer) == "Rename Group")
        #expect(Palette.title(of: .details, offer: offer) == "Group Details")
    }

    @Test func aRefusedMessageGoesBackInTheBoxOrStaysToBeTriedAgain() async throws {
        let room = GroupRoom(id: "g")
        let first = room.queue("one")
        room.refused(first, "Couldn't send that.")
        #expect(room.draft == "one")
        #expect(room.sending.isEmpty)
        // With words in the box, it stays where it was said and nothing typed is lost.
        let second = room.queue("two")
        room.refused(second, "Couldn't send that.")
        #expect(room.draft == "one")
        #expect(room.outgoing(second)?.going == .refused)
        room.drop(second)
        #expect(room.sending.isEmpty)
    }

    @Test func aGatewayThatDoesNotRunGroupsTakesNothingSaid() async throws {
        let (pretend, roster, defaults, suite) = try await loaded("groups-no-driver")
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        #expect(!roster.runsGroups)
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        let room = roster.room(for: weekend)
        await until("its log") { room.phase == .loaded }
        room.draft = "hello"
        roster.send(in: weekend)
        #expect(room.draft == "hello")
        #expect(room.sending.isEmpty)
    }

    @Test func aListReadBeforeAGroupWasDeletedDoesNotBringItBack() async throws {
        let (pretend, roster, defaults, suite) = try await loaded()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        let club = try #require(roster.groups.first { $0.id == "room-reading" })
        // A reading of the list is begun, and the group is deleted before it is taken.
        roster.refreshGroups()
        #expect(await roster.delete(club) == nil)
        try await Task.sleep(for: .milliseconds(500))
        #expect(!roster.groups.contains { $0.id == "room-reading" })
        #expect(roster.groupState.rooms["room-reading"] == nil)
        // A late answer for it never brings its cache back.
        roster.read(club)
        #expect(roster.groupState.rooms["room-reading"] == nil)
    }

    @Test func showingAGroupDoesNotCountTheBotBehindItAsLookedAt() async throws {
        let (pretend, roster, defaults, suite) = try await loaded()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        let main = try #require(roster.mainBot)
        roster.selectedID = main.id
        #expect(await roster.markAsUnread(main) == nil)
        // Stay on the bot as marked; a group is opened over it.
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        try await Task.sleep(for: .milliseconds(300))
        #expect(roster.showsDot(for: main))
    }

    @Test func aGroupIsMadeRenamedAndDeleted() async throws {
        let (pretend, roster, defaults, suite) = try await loaded("groups-empty")
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("group chats to be offered") { roster.offersGroups }
        #expect(roster.groups.isEmpty)
        let members = Array(roster.seatableBots.prefix(2))
        #expect(members.count == 2)
        let id = UUID().uuidString.lowercased()
        #expect(await roster.makeGroup(named: "Allotment", of: members, id: id) == nil)
        #expect(roster.showingGroup?.name == "Allotment")
        // Asked again under the same id, no second group is made.
        #expect(await roster.makeGroup(named: "Allotment", of: members, id: id) == nil)
        await until("the list") { roster.groups.count == 1 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(roster.groups.count == 1)

        let made = try #require(roster.groups.first)
        #expect(made.members.map(\.profile) == members.map(\.id))
        #expect(await roster.rename(made, to: "Allotment rota") == nil)
        #expect(roster.groups.first?.name == "Allotment rota")

        #expect(await roster.delete(try #require(roster.groups.first)) == nil)
        #expect(roster.groups.isEmpty)
        #expect(roster.showingGroup == nil)
    }

    @Test func aGroupMarkedUnreadKeepsItsDotUntilTurnedToAgain() async throws {
        let (pretend, roster, defaults, suite) = try await loaded()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        await until("its log") { roster.room(for: weekend).phase == .loaded }
        roster.mark(weekend, unread: true)
        #expect(roster.showsDot(for: weekend))
        // Read in again while it shows, it keeps the mark.
        roster.read(weekend)
        try await Task.sleep(for: .milliseconds(300))
        #expect(roster.showsDot(for: weekend))
        roster.mark(weekend, unread: false)
        #expect(!roster.showsDot(for: weekend))
        roster.mark(weekend, unread: true)
        roster.selectedID = roster.mainBot?.id
        #expect(roster.showsDot(for: weekend))
        roster.show(weekend)
        #expect(!roster.showsDot(for: weekend))

        // A mark outlasts the app: another run, here or on another device, finds it, until the group is turned to.
        roster.selectedID = roster.mainBot?.id
        roster.mark(weekend, unread: true)
        let again = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await again.load()
        await until("the groups again") { again.groups.count == 2 }
        let found = try #require(again.groups.first { $0.id == "room-weekend" })
        #expect(again.showsDot(for: found))
        again.show(found)
        #expect(!again.showsDot(for: found))
        // Once the gateway has it, nothing of it is kept on this Mac.
        await until("the marks to be saved") { again.groupState.unsaved.isEmpty }
        #expect(again.mainBot?.groupNotes.unread == [:])
        #expect(!defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix("groups.") })
    }

    @Test func searchFindsAGroupByItsNameAndItsBots() {
        let bots = [Palette.Entry(id: "garden", title: "Garden", preview: "")]
        let groups = [
            Palette.Entry(id: "room-weekend", title: "Weekend plans", preview: "Trips: the 9:40", also: "Hermes, Garden, Trips"),
            Palette.Entry(id: "room-reading", title: "Book club", preview: "", also: "Reading List, Hermes"),
        ]
        func found(_ query: String) -> [PaletteItem] {
            Palette.search(for: query, bots: bots, chats: [], serverHits: [], mode: .bots, offer: Palette.Offer(), groups: groups).bots
        }
        #expect(found("") == [.bot("garden"), .group("room-weekend"), .group("room-reading")])
        #expect(found("book") == [.group("room-reading")])
        // A bot's name finds the bot first, then the groups it is in.
        #expect(found("garden") == [.bot("garden"), .group("room-weekend")])
        #expect(found("9:40") == [.group("room-weekend")])
    }

    @Test func facesGatherIntoTheSlotABotsFaceHas() {
        #expect(GroupCluster.places(for: 2).at.count == 2)
        #expect(GroupCluster.places(for: 3).at.count == 3)
        #expect(GroupCluster.places(for: 4).at.count == 4)
        // Every face stays inside the square.
        for count in 1...4 {
            let (size, places) = GroupCluster.places(for: count)
            for place in places {
                #expect(place.x - size / 2 >= -0.01 && place.x + size / 2 <= 1.01)
                #expect(place.y - size / 2 >= -0.01 && place.y + size / 2 <= 1.01)
            }
        }
    }

    // MARK: Who answers, going on past the cap, and files

    @Test func whoAnswersIsReadAndSavedWithTheGroupsOtherSettings() async throws {
        let (pretend, roster, defaults, suite) = try await loaded("groups-more")
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 3 }
        let yard = try #require(roster.groups.first { $0.id == "room-yard" })
        roster.show(yard)
        let room = roster.room(for: yard)
        await until("its log") { room.phase == .loaded }
        #expect(room.status.settings?.routing == .lead(memberID: "garden"))
        #expect(room.status.canPickAutomatically)
        #expect(roster.groupState.support?.setsRouting == true)

        #expect(await roster.setRouting(.automatic, in: yard) == nil)
        await until("the gateway to say so") { room.status.settings?.routing == .automatic }
        // A lead who is not one of the group's bots is refused, and what was there stays.
        #expect(await roster.setRouting(.lead(memberID: "nobody"), in: yard) != nil)
        let client = try await roster.liveClient()
        let kept = try #require(try await client.groupSettings(yard.id))
        #expect(kept.routing == .automatic)
        // What Hermes's own app wrote there goes back as it was.
        #expect(kept.purpose == "Keep the yard going through summer.")
        #expect(kept.notes == "Water before nine.")
        #expect(room.leadBeingSaved == nil)
    }

    @Test func aGroupMadeWithALeadIsGivenIt() async throws {
        let (pretend, roster, defaults, suite) = try await loaded()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        let bots = roster.bots.filter { ["garden", "trips"].contains($0.id) }
        #expect(await roster.makeGroup(named: "Two", of: bots, id: "room-two", lead: .bot("trips")) == nil)
        let client = try await roster.liveClient()
        #expect(try await client.groupSettings("room-two")?.routing == .lead(memberID: "trips"))
    }

    @Test func aMessageALeadGaveAwayAndAPauseAreLinesAndThePauseCanBeContinued() async throws {
        let (pretend, roster, defaults, suite) = try await loaded("groups-more")
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 3 }
        let yard = try #require(roster.groups.first { $0.id == "room-yard" })
        roster.show(yard)
        let room = roster.room(for: yard)
        await until("its log") { room.phase == .loaded && !room.items.isEmpty }
        #expect(room.items.contains { if case .line(_, "Garden → Trips") = $0 { true } else { false } })
        guard case .paused(_, let discussion, true)? = room.items.last else {
            Issue.record("The group should end paused, with Continue on offer")
            return
        }
        let said = room.items.count
        roster.goOn(with: discussion, in: yard)
        await until("the bots to go on") { room.items.count > said && !room.status.isWorking && room.continuing.isEmpty }
        // Continued, the pause is no longer one to continue.
        #expect(room.items.contains { if case .paused(_, _, false) = $0 { true } else { false } })
        #expect(!room.items.contains { if case .paused(_, _, true) = $0 { true } else { false } })
    }

    @Test func filesGoWithWhatIsSaidAndComeBackFromTheLog() async throws {
        let (pretend, roster, defaults, suite) = try await loaded()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        let room = roster.room(for: weekend)
        await until("its log") { room.phase == .loaded }
        #expect(roster.groupState.support?.takesFiles == true)

        let notes = Data("water bed C".utf8)
        room.attachments = [PickedFile(name: "notes.txt", data: notes, type: "text/plain", isPicture: false)]
        room.draft = "@garden send a picture of the beds"
        roster.send(in: weekend)
        #expect(room.attachments.isEmpty)
        await until("Garden's answer") { !room.status.isWorking && room.sending.isEmpty && room.items.contains { if case .member(_, _, _, _, let files) = $0 { !files.isEmpty } else { false } } }

        // Mine, as the log has it, and its bytes as they went.
        let mine = room.items.compactMap { item -> (String, [GroupFile])? in
            if case .person(let id, _, let files, _, nil) = item, !files.isEmpty { (id, files) } else { nil }
        }
        let (event, files) = try #require(mine.last)
        #expect(files.map(\.name) == ["notes.txt"])
        #expect(files[0].kind == "file")
        #expect(try await roster.groupFile(files[0], of: event, in: weekend) == notes)

        // What the bot handed over: a picture and a file.
        let theirs = room.items.compactMap { item -> (String, [GroupFile])? in
            if case .member(let id, _, _, _, let files) = item, !files.isEmpty { (id, files) } else { nil }
        }
        let (answer, handed) = try #require(theirs.last)
        #expect(handed.map(\.kind) == ["image", "pdf"])
        let picture = try await roster.groupFile(handed[0], of: answer, in: weekend)
        #expect(HandedFile.picture(from: picture, noLargerThan: 100) != nil)
    }

    @Test func aFileTheGatewayRefusesLeavesTheMessageUnsentWithItsWordsAndFilesBack() async throws {
        let (pretend, roster, defaults, suite) = try await loaded()
        defer { defaults.removePersistentDomain(forName: suite) }
        await until("the groups") { roster.groups.count == 2 }
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        let room = roster.room(for: weekend)
        await until("its log") { room.phase == .loaded }
        let before = room.items.count

        room.attachments = [PickedFile(name: "refuse me.txt", data: Data("x".utf8), type: "text/plain", isPicture: false)]
        room.draft = "with a file"
        roster.send(in: weekend)
        await until("the refusal") { room.problem != nil }
        #expect(room.problem == "Couldn't send that. The gateway wouldn't take refuse me.txt.")
        #expect(room.draft == "with a file")
        #expect(room.attachments.map(\.name) == ["refuse me.txt"])
        #expect(room.sending.isEmpty)
        #expect(room.items.count == before)
        // Nothing was said: the log read again holds no more, and the gateway was never
        // asked to say it.
        roster.read(weekend)
        await until("the log read again") { room.reading == nil }
        #expect(room.items.count == before)
        let (data, _) = try await URLSession.shared.data(from: URL(string: "http://\(pretend.address)/api/status")!)
        let status = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((status["group_sends"] as? [String: Any])?.isEmpty == true)
    }

    @Test func filesTheGatewayMayHaveLetGoAreHandedOverAfresh() {
        let room = GroupRoom(id: "room")
        let id = room.queue("with a file", with: [PickedFile(name: "a.txt", data: Data("a".utf8), type: "text/plain", isPicture: false)])
        let kept = [GroupFile(id: "f1", kind: "file", name: "a.txt", mime: "text/plain", size: 1)]
        room.noteFiles(kept, of: id)
        #expect(room.filesStillKept(of: id) == kept)
        #expect(room.outgoing(id)?.handings == 0)
        // Past the time they are gone by, the ids are let go and the next handing is a new round.
        #expect(room.filesStillKept(of: id, for: .zero).isEmpty)
        #expect(room.outgoing(id)?.handings == 1)
        #expect(room.outgoing(id)?.files == nil)
        // A round that broke off part way, with no names noted, is let go in time too.
        room.beginHanding(of: id)
        #expect(room.filesStillKept(of: id).isEmpty && room.outgoing(id)?.handings == 1)
        #expect(room.filesStillKept(of: id, for: .zero).isEmpty)
        #expect(room.outgoing(id)?.handings == 2)
    }

    @Test func aHandleInAGroupNamesItsSeatNotWhicheverBotHasThatId() async throws {
        let (pretend, roster, defaults, suite) = try await loaded()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = pretend
        await until("the groups") { roster.groups.count == 2 }
        // Seated elsewhere: Garden under another handle, and a bot of another gateway under
        // the handle a bot here has for its id.
        let group = GroupChat(id: "room-x", name: "X", members: [
            GroupMember(id: "s1", profile: "garden", handle: "plants"),
            GroupMember(id: "s2", profile: "someone-elsewhere", handle: "trips"),
        ])
        let book = roster.mentionBook(in: group)
        #expect(book.byHandle["plants"]?.id == "garden")
        #expect(book.byHandle["trips"] == nil)
        // "@all" and "@everyone" mean every bot in a group, never a bot of that id.
        var global = MentionBook()
        global.byHandle["all"] = .init(id: "all", name: "All", look: roster.look(for: roster.bots[0]))
        #expect(Mentions.drawn(AttributedString("@all hello"), global).runs.contains { $0[MentionKey.self] != nil })
        #expect(book.byHandle["all"] == nil && book.byHandle["everyone"] == nil)
        #expect(!Mentions.drawn(AttributedString("@all hello"), book).runs.contains { $0[MentionKey.self] != nil })
        #expect(roster.mentionBook.byHandle["trips"]?.id == "trips")
        // A handle is the whole of what Hermes would route by: one that goes on past a full
        // stop or a colon is another handle, and names no bot here.
        func names(_ words: String) -> [String] {
            Mentions.drawn(AttributedString(words), book).runs.compactMap { $0[MentionKey.self]?.id }
        }
        #expect(names("ask @plants, then @plants") == ["garden", "garden"])
        #expect(names("ask @plants.east and @plants: and @plants.") == [])
        // In a bot's own chat a full stop after a handle is the sentence's.
        #expect(Mentions.drawn(AttributedString("ask @trips."), roster.mentionBook).runs.contains { $0[MentionKey.self]?.id == "trips" })
    }

    @Test func placesAreHeldForDroppedFilesUntilTheyCome() {
        let room = GroupRoom(id: "room")
        let held = room.expect(20)
        #expect(held == GroupFile.mostPerMessage)
        #expect(room.filesBeingRead == held && !room.canAttach)
        // None of them turned out to be a file: the places are let go.
        room.attach([], held: held)
        #expect(room.filesBeingRead == 0 && room.canAttach)
    }

    @Test func aFileGoesUnderTheTypeItsBytesBearOut() {
        #expect(GroupFile.typeToDeclare("text/csv", for: Data("a,b".utf8)) == "text/csv")
        #expect(GroupFile.typeToDeclare("text/csv", for: Data([0x61, 0xE9, 0x62])) == "application/octet-stream")
        #expect(GroupFile.typeToDeclare("image/svg+xml", for: Data("<svg/>".utf8)) == "application/octet-stream")
        #expect(GroupFile.typeToDeclare("image/png", for: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0])) == "image/png")
        #expect(GroupFile.typeToDeclare("image/png", for: Data([0xFF, 0xD8, 0xFF, 0xE0])) == "application/octet-stream")
        #expect(GroupFile.typeToDeclare("application/pdf", for: Data("%PDF-1.7".utf8)) == "application/pdf")
        #expect(GroupFile.typeToDeclare("application/zip", for: Data([1, 2, 3])) == "application/zip")
    }

    @Test func aGroupTakesLessThanABotsChatDoes() async throws {
        let room = GroupRoom(id: "r")
        let big = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: FileManager.default.temporaryDirectory, create: true).appendingPathComponent("big.bin")
        defer { try? FileManager.default.removeItem(at: big.deletingLastPathComponent()) }
        try Data(count: GroupFile.mostBytes + 1).write(to: big)
        room.attach([big])
        await until("the file to be read") { room.filesBeingRead == 0 && room.attachProblem != nil }
        #expect(room.attachments.isEmpty)
        #expect(room.attachProblem?.contains("too large") == true)
    }
}
