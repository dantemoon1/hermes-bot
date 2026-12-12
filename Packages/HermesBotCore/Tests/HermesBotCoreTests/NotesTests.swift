import Foundation
import HermesBotUI
import HermesKit
import Testing
@testable import HermesBotCore
import PretendGateway

/// What this app notes on the gateway, and that it follows the person between devices: two
/// rosters stand for two devices. Against the pretend gateway, which keeps revisions of an
/// app's notes as Hermes does, and whose "no-revisions" modes are Hermes from before it did.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct NotesTests {
    /// Settings and a saved gateway of a device's own.
    private final class Device {
        let name = "NotesTests-\(UUID().uuidString)"
        let defaults: UserDefaults
        let store: GatewayStore
        init() {
            defaults = UserDefaults(suiteName: name)!
            store = GatewayStore(suite: name, service: name)
        }
        deinit {
            try? store.clear()
            defaults.removePersistentDomain(forName: name)
        }
        /// What is kept here of group chats.
        var groupKeys: [String] { defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("groups.") }.sorted() }
    }

    private func soon(_ what: String, within seconds: Double = 12, _ isSo: () async throws -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(seconds)
        while !(try await isSo()) {
            try #require(Date.now < deadline, "Still waiting after \(seconds) seconds: \(what)")
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func open(_ address: String, on device: Device) async -> RosterModel {
        let roster = RosterModel(gateway: (address, "demo"), modeDefaults: device.defaults)
        await roster.load()
        return roster
    }

    private func withGroups(_ address: String, on device: Device) async throws -> RosterModel {
        let roster = await open(address, on: device)
        try await soon("the groups are listed") { roster.offersGroups && !roster.groups.isEmpty }
        return roster
    }

    /// The gateway as it is, through a connection of its own.
    private func client(_ pretend: Pretend) async throws -> GatewayClient {
        let client = GatewayClient(endpoint: try #require(GatewayEndpoint(pretend.address)), token: "demo")
        await client.connect()
        return client
    }

    /// Our notes on a bot as the gateway holds them.
    private func ours(_ id: String = "default", on client: GatewayClient) async throws -> [String: JSONValue] {
        let bot = try #require(try await client.listBots().first { $0.id == id })
        guard case .object(let ours)? = bot.uiMeta["hermes-bot"] else { return [:] }
        return ours
    }

    private func ask(_ pretend: Pretend, _ path: String) async throws -> JSONValue {
        let (data, _) = try await URLSession.shared.data(from: URL(string: "http://\(pretend.address)/api/\(path)")!)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    private func settled(_ roster: RosterModel) async throws {
        try await soon("what happened here is saved") { roster.groupState.unsaved.isEmpty && roster.mainNotesSaving == nil }
    }

    // MARK: A change, put on the notes as they stand

    @Test func aGroupsReadPlaceNeverMovesBack() {
        var ours: [String: JSONValue] = ["title": .string("Main")]
        GroupNotes.Change(read: ["a": 9, "b": 3], firstSeen: ["c": 5]).apply(to: &ours)
        #expect(GroupNotes(.object(ours)).read == ["a": 9, "b": 3, "c": 5])
        GroupNotes.Change(read: ["a": 4, "b": 8]).apply(to: &ours)
        #expect(GroupNotes(.object(ours)).read == ["a": 9, "b": 8, "c": 5])
        #expect(ours["title"] == .string("Main"))
    }

    /// Another device may have looked before, and what came after it is not read for being new here.
    @Test func aGroupFirstSeenHereSaysNothingOverWhatIsKnown() {
        var ours: [String: JSONValue] = [GroupNotes.readKey: .object(["a": .number(2)])]
        GroupNotes.Change(firstSeen: ["a": 7, "b": 4]).apply(to: &ours)
        #expect(GroupNotes(.object(ours)).read == ["a": 2, "b": 4])
    }

    @Test func aMarkComesOffOnlyIfMadeBeforeTheLook() {
        let made = Date(timeIntervalSince1970: 1000)
        var ours: [String: JSONValue] = [:]
        GroupNotes.Change(marks: ["a": .on(made), "b": .on(made)]).apply(to: &ours)
        GroupNotes.Change(marks: ["a": .off(before: made - 1), "b": .off(before: made + 1)]).apply(to: &ours)
        #expect(GroupNotes(.object(ours)).unread == ["a": made])
        // The last of them gone, nothing is left behind.
        GroupNotes.Change(marks: ["a": .off(before: made + 1)]).apply(to: &ours)
        #expect(ours.isEmpty)
    }

    /// One that reaches the gateway late does not stand in for one made since, which a look
    /// between the two could then take off.
    @Test func theLaterOfTwoMarksStands() {
        let made = Date(timeIntervalSince1970: 1000)
        var ours: [String: JSONValue] = [:]
        GroupNotes.Change(marks: ["a": .on(made + 2)]).apply(to: &ours)
        GroupNotes.Change(marks: ["a": .on(made)]).apply(to: &ours)
        GroupNotes.Change(marks: ["a": .off(before: made + 1)]).apply(to: &ours)
        #expect(GroupNotes(.object(ours)).unread == ["a": made + 2])
    }

    /// A mark looked past while an earlier look was still being saved is taken off all the same.
    @Test func aMarkMadeBetweenTwoLooksIsTakenOff() async throws {
        let state = GroupsState()
        state.turned(to: "a")
        state.mark("a", unread: false)
        let saving = state.unsaved
        try await Task.sleep(for: .milliseconds(5))
        let theirs = Date.now
        try await Task.sleep(for: .milliseconds(5))
        state.turned(to: "a")
        var notes = GroupNotes()
        notes.unread["a"] = theirs
        state.hold(notes)
        state.saved(saving)
        state.hold(notes)
        #expect(!state.isMarked("a"))
        #expect(state.unsaved.marks["a"] != nil)
    }

    /// What is owed to the gateway means the same after the app is quit: a group first seen is
    /// still only that, and a mark taken off stays off.
    @Test func whatIsOwedOutlastsTheApp() throws {
        let device = Device()
        let state = GroupsState()
        state.bind(gateway: "id", address: "address", defaults: device.defaults)
        state.noteFirstSight(of: "a", at: 10)
        state.note("b", seenThrough: 3)
        state.mark("c", unread: true)
        state.mark("d", unread: false)
        let again = GroupsState()
        again.bind(gateway: "id", address: "elsewhere", defaults: device.defaults)
        #expect(again.unsaved == state.unsaved)
        var notes = GroupNotes()
        notes.read["a"] = 4
        notes.unread["d"] = .now - 60
        again.hold(notes)
        #expect(again.seen("a") == 4)
        #expect(!again.isMarked("d"))
        #expect(again.isMarked("c"))
        again.saved(again.unsaved)
        #expect(device.groupKeys.isEmpty)
    }

    @Test func aGroupThatIsNoMoreIsLetGoOf() {
        var ours: [String: JSONValue] = [:]
        GroupNotes.Change(read: ["a": 9, "b": 3], marks: ["a": .on(.now)]).apply(to: &ours)
        GroupNotes.Change(gone: ["a"]).apply(to: &ours)
        #expect(GroupNotes(.object(ours)).ids == ["b"])
        GroupNotes.Change(gone: ["b"]).apply(to: &ours)
        #expect(ours.isEmpty)
    }

    /// What happened while a save was on its way is still to be saved.
    @Test func whatWasSavedIsNoLongerOwedAndNothingNewerIsLost() {
        var owed = GroupNotes.Change(read: ["a": 9, "b": 3], marks: ["a": .off(before: Date(timeIntervalSince1970: 5))], gone: ["z"])
        let saved = owed
        owed.read["a"] = 12
        owed.marks["b"] = .on(Date(timeIntervalSince1970: 6))
        owed.settle(saved)
        #expect(owed == GroupNotes.Change(read: ["a": 12], marks: ["b": .on(Date(timeIntervalSince1970: 6))]))
    }

    /// One gateway's notes kept on a device under two names for it come to the same whichever
    /// is taken up first.
    @Test func whatWasKeptUnderTwoNamesIsTakenUpInEitherOrder() {
        func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }
        let one = GroupNotes.Change(read: ["a": 4, "c": 2], firstSeen: ["b": 9], marks: ["x": .on(at(5)), "y": .off(before: at(8))])
        let two = GroupNotes.Change(read: ["a": 7], firstSeen: ["b": 5, "c": 6], marks: ["x": .off(before: at(6)), "y": .on(at(7))])
        var (first, second) = (one, two)
        first.take(two)
        second.take(one)
        #expect(first == second)
        #expect(first == GroupNotes.Change(read: ["a": 7, "c": 2], firstSeen: ["b": 5], marks: ["x": .off(before: at(6)), "y": .off(before: at(8))]))
    }

    /// Read since at another address, a group marked by the app as it was stays read.
    @Test func aMarkFromBeforeDoesNotStandOverWhatHasHappenedSince() {
        let device = Device()
        let state = GroupsState()
        state.bind(gateway: "id", address: "one", defaults: device.defaults)
        state.mark("a", unread: false)
        device.defaults.set(["a", "b"], forKey: "groups.unread.two")
        let again = GroupsState()
        again.bind(gateway: "id", address: "two", defaults: device.defaults)
        #expect(again.unsaved.marks["a"] == state.unsaved.marks["a"])
        #expect(again.isMarked("b"))
    }

    /// Whatever another app or version left there is not taken for a place.
    @Test func notesThatMakeNoSenseAreLeftOut() {
        let ours: JSONValue = .object([
            GroupNotes.readKey: .object(["a": .string("x"), "b": .number(-1), "c": .number(1.5), "d": .number(4), "e": .number(1e300)]),
            GroupNotes.unreadKey: .array([]),
        ])
        #expect(GroupNotes(ours).read == ["d": 4])
        #expect(GroupNotes(ours).unread.isEmpty)
        #expect(GroupNotes(nil).ids.isEmpty)
    }

    // MARK: Two devices at once

    /// Two devices changing different things of one bot's at the same moment, again and
    /// again: each time both changes stand.
    @Test func twoDevicesSavingAtOnceKeepBothChanges() async throws {
        let pretend = try await Pretend()
        let (mac, phone) = (Device(), Device())
        let a = await open(pretend.address, on: mac)
        let b = await open(pretend.address, on: phone)
        let direct = try await client(pretend)
        let looks = AvatarColor.allCases.map { AvatarLook(shape: .flower, color: $0) }
        for round in 0..<8 {
            let onA = try #require(a.bots.first { $0.id == "trips" })
            let onB = try #require(b.bots.first { $0.id == "trips" })
            let look = looks[round % looks.count]
            async let first = a.update(onA, title: "Trips \(round)")
            async let second = b.pin(onB, round.isMultiple(of: 2))
            async let third = b.update(onB, look: look)
            async let fourth = a.markAsUnread(onA)
            let problems = await [first, second, third, fourth]
            #expect(problems == [nil, nil, nil, nil])
            let held = try await ours("trips", on: direct)
            #expect(held["title"] == .string("Trips \(round)"))
            #expect((held["pinned"] == .bool(true)) == round.isMultiple(of: 2))
            #expect(held["unread"]?.numberValue != nil)
            #expect(held["avatar"]?["color"]?.stringValue == look.color.rawValue)
        }
        // And they did meet, or nothing was tried.
        #expect(try await ask(pretend, "status")["overtaken"]?.numberValue ?? 0 > 0)
        await direct.disconnect()
    }

    /// The same for what is kept of groups, where every device writes one place.
    @Test func twoDevicesReadingDifferentGroupsKeepBothPlaces() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let (mac, phone) = (Device(), Device())
        let a = try await withGroups(pretend.address, on: mac)
        let b = try await withGroups(pretend.address, on: phone)
        try await settled(a)
        try await settled(b)
        for round in 1...4 {
            a.groupState.note("room-weekend", seenThrough: 100 * round)
            b.groupState.note("room-reading", seenThrough: 1000 * round)
            b.groupState.mark("room-weekend", unread: !round.isMultiple(of: 2))
            // Both at the same moment, whatever each was waiting for.
            for roster in [a, b] {
                roster.mainNotesSaving?.cancel()
                roster.mainNotesSaving = nil
                roster.saveMainNotes(after: .zero)
            }
            try await settled(a)
            try await settled(b)
            let direct = try await client(pretend)
            let held = GroupNotes(.object(try await ours(on: direct)))
            #expect(held.read["room-weekend"] == 100 * round)
            #expect(held.read["room-reading"] == 1000 * round)
            #expect((held.unread["room-weekend"] != nil) == !round.isMultiple(of: 2))
            await direct.disconnect()
        }
    }

    /// Another device's save got in between the reading and the writing, twice: it is kept, and so is ours.
    @Test func aSaveThatLostTheRaceIsPutOnTopOfTheOther() async throws {
        let pretend = try await Pretend()
        let device = Device()
        let roster = await open(pretend.address, on: device)
        let direct = try await client(pretend)
        try await soon("the first reading is noted") { try await ours("trips", on: direct)["read"] != nil }
        _ = try await ask(pretend, "overtake?bot=trips&n=2")
        #expect(await roster.update(try #require(roster.bots.first { $0.id == "trips" }), title: "Away") == nil)
        let held = try await ours("trips", on: direct)
        #expect(held["title"] == .string("Away"))
        #expect(held["elsewhere"] == .number(2))
        #expect(try await ask(pretend, "status")["overtaken"] == .number(2))
        await direct.disconnect()
    }

    /// It gives up after a few tries, says the change did not stay, and puts nothing away.
    @Test func aSaveThatKeepsLosingIsSaidAndTakesNothingAway() async throws {
        let pretend = try await Pretend()
        let device = Device()
        let roster = await open(pretend.address, on: device)
        let direct = try await client(pretend)
        try await soon("the first reading is noted") { try await ours("trips", on: direct)["read"] != nil }
        let trips = try #require(roster.bots.first { $0.id == "trips" })
        _ = try await ask(pretend, "overtake?bot=trips&n=1000")
        #expect(await roster.pin(trips, true) == "Couldn't save that.")
        #expect(!roster.isPinned(trips))
        #expect(!roster.cannotEditBots)
        #expect(try await ask(pretend, "status")["overtaken"] == .number(Double(RosterModel.notesTries)))
        #expect(try await ours("trips", on: direct)["pinned"] == nil)
        // The other device done, it stays.
        _ = try await ask(pretend, "overtake?bot=trips&n=0")
        #expect(await roster.pin(trips, true) == nil)
        #expect(try await ours("trips", on: direct)["pinned"] == .bool(true))
        await direct.disconnect()
    }

    /// A gateway from before revisions is sent none (it would refuse the field), and saves as it
    /// always did: what another device wrote in between is lost, which only a revision can stop.
    @Test func anOlderGatewayIsSentNoRevision() async throws {
        let pretend = try await Pretend(whenBusy: "no-revisions")
        let device = Device()
        let roster = await open(pretend.address, on: device)
        let direct = try await client(pretend)
        try await soon("the first reading is noted") { try await ours("trips", on: direct)["read"] != nil }
        _ = try await ask(pretend, "overtake?bot=trips&n=1")
        #expect(await roster.update(try #require(roster.bots.first { $0.id == "trips" }), title: "Away") == nil)
        let held = try await ours("trips", on: direct)
        #expect(held["title"] == .string("Away"))
        #expect(held["elsewhere"] == nil)
        #expect(try await ask(pretend, "status")["overtaken"] == .number(0))
        await direct.disconnect()
    }

    /// The first save of a bot made here goes the same way: what another device noted on it
    /// in the moment between is kept.
    @Test func aNewBotsNameGoesOnTopOfWhatIsThere() async throws {
        let pretend = try await Pretend()
        let device = Device()
        let roster = await open(pretend.address, on: device)
        _ = try await ask(pretend, "overtake?bot=night-sky&n=1")
        #expect(await roster.createBot(named: "Night Sky", look: AvatarLook(shape: .flower, color: .blue)) == .made)
        let direct = try await client(pretend)
        let held = try await ours("night-sky", on: direct)
        #expect(held["title"] == .string("Night Sky"))
        #expect(held["elsewhere"] == .number(1))
        await direct.disconnect()
    }

    // MARK: Groups

    @Test func aGroupReadOnOneDeviceIsReadOnTheOther() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let (mac, phone) = (Device(), Device())
        let a = try await withGroups(pretend.address, on: mac)
        let b = try await withGroups(pretend.address, on: phone)
        try await settled(a)
        try await settled(b)
        // Said from a third place, so neither of these was looking.
        let direct = try await client(pretend)
        _ = try await direct.request("groups.send", .object([
            "room_id": .string("room-weekend"), "event_id": .string("e1"),
            "payload": .object(["text": .string("@garden shall we?"), "thread_id": .string("e1")]),
        ]))
        func weekend(_ roster: RosterModel) throws -> GroupChat { try #require(roster.groups.first { $0.id == "room-weekend" }) }
        try await soon("both have the dot") { try a.isUnread(weekend(a)) && b.isUnread(weekend(b)) }
        try await soon("the bot has answered") { a.groupState.rooms["room-weekend"]?.status.isWorking == false }
        a.show(try weekend(a))
        try await soon("it is read here") { !a.isUnread(try weekend(a)) }
        try await settled(a)
        // Not told of it, the other finds out when it next reads its bots: coming to the front does.
        b.cameToFront()
        try await soon("it is read there") { !b.isUnread(try weekend(b)) }
        #expect(mac.groupKeys.isEmpty)
        await direct.disconnect()
    }

    @Test func aGroupMarkedUnreadOnOneDeviceIsMarkedOnTheOtherUntilEitherTurnsToIt() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let (mac, phone) = (Device(), Device())
        let a = try await withGroups(pretend.address, on: mac)
        let b = try await withGroups(pretend.address, on: phone)
        let weekend = try #require(a.groups.first { $0.id == "room-weekend" })
        a.mark(weekend, unread: true)
        #expect(a.isUnread(weekend))
        try await settled(a)
        _ = await b.refreshBots()
        #expect(b.isUnread(weekend))
        let place = b.groupState.seen(weekend.id)
        b.show(weekend)
        b.leaveGroup()
        #expect(!b.isUnread(weekend))
        try await settled(b)
        _ = await a.refreshBots()
        #expect(!a.isUnread(weekend))
        // The mark never moved back how far it was read.
        #expect(try #require(a.groupState.seen(weekend.id)) >= (place ?? 0))
        let direct = try await client(pretend)
        #expect(try await ours(on: direct)[GroupNotes.unreadKey] == nil)
        await direct.disconnect()
    }

    /// A mark made before this device last turned to the group is taken off, though only now heard of.
    @Test func aMarkAlreadyLookedPastIsTakenOffWhenHeardOf() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let (mac, phone) = (Device(), Device())
        let a = try await withGroups(pretend.address, on: mac)
        let b = try await withGroups(pretend.address, on: phone)
        let weekend = try #require(a.groups.first { $0.id == "room-weekend" })
        a.mark(weekend, unread: true)
        try await settled(a)
        try await Task.sleep(for: .milliseconds(50))
        b.show(weekend)
        b.leaveGroup()
        _ = await b.refreshBots()
        #expect(!b.isUnread(weekend))
        try await settled(b)
        _ = await a.refreshBots()
        #expect(!a.isUnread(weekend))
    }

    @Test func aDeletedGroupIsLetGoOfOnTheGateway() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let device = Device()
        let roster = try await withGroups(pretend.address, on: device)
        try await settled(roster)
        let direct = try await client(pretend)
        #expect(GroupNotes(.object(try await ours(on: direct))).ids == ["room-weekend", "room-reading"])
        #expect(await roster.delete(try #require(roster.groups.first { $0.id == "room-weekend" })) == nil)
        try await settled(roster)
        #expect(GroupNotes(.object(try await ours(on: direct))).ids == ["room-reading"])
        // And one deleted elsewhere while the app was away.
        _ = try await direct.request("groups.disband", .object(["room_id": .string("room-reading"), "cancel_id": .string("c")]))
        roster.groupState.notesChanged = nil
        let again = await open(pretend.address, on: Device())
        try await soon("the notes hold no group") { GroupNotes(.object(try await ours(on: direct))).ids.isEmpty }
        #expect(again.groups.isEmpty)
        await direct.disconnect()
    }

    /// Asked which groups have ended, the gateway may fail to say: a later reading of the
    /// list asks again, and none before a moment has passed.
    @Test func whichGroupsEndedIsAskedAgainWhenTheGatewayDidNotSay() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let first = try await withGroups(pretend.address, on: Device())
        try await settled(first)
        first.groupState.notesChanged = nil
        let direct = try await client(pretend)
        _ = try await direct.request("groups.disband", .object(["room_id": .string("room-reading"), "cancel_id": .string("c")]))
        _ = try await ask(pretend, "refuse-ended?n=50")
        let roster = try await withGroups(pretend.address, on: Device())
        try await soon("the asking fails") { roster.groupState.askWhetherEndedAfter != nil }
        #expect(roster.groupState.askedWhetherEnded.isEmpty)
        roster.refreshGroups()
        try await soon("the list is read") { roster.groupState.listing == nil }
        #expect(roster.groupState.askedWhetherEnded.isEmpty)
        #expect(roster.groupState.held.ids.contains("room-reading"))

        _ = try await ask(pretend, "refuse-ended?n=0")
        roster.groupState.askWhetherEndedAfter = .now
        roster.refreshGroups()
        try await soon("it is let go of") { GroupNotes(.object(try await ours(on: direct))).ids == ["room-weekend"] }
        #expect(roster.groupState.askWhetherEndedAfter == nil)
        await direct.disconnect()
    }

    /// A group may only be out of reach of how this device signed in: not listed is not deleted.
    @Test func aGroupNotListedKeepsItsNotes() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let first = try await withGroups(pretend.address, on: Device())
        try await settled(first)
        first.groupState.notesChanged = nil
        _ = try await ask(pretend, "hide-group?room=room-weekend")
        let roster = try await withGroups(pretend.address, on: Device())
        try await soon("it has been asked about") { roster.groupState.askedWhetherEnded == ["room-weekend"] }
        #expect(roster.groups.map(\.id) == ["room-reading"])
        roster.groupState.mark("room-reading", unread: true)
        try await settled(roster)
        let direct = try await client(pretend)
        #expect(GroupNotes(.object(try await ours(on: direct))).ids == ["room-weekend", "room-reading"])
        await direct.disconnect()
    }

    /// Nor is one that leaves the list: what is noted of it stays, owed or saved, and is there
    /// when it is back.
    @Test func aGroupThatLeavesTheListKeepsItsNotes() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let roster = try await withGroups(pretend.address, on: Device())
        let direct = try await client(pretend)
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        try await soon("it is read") { roster.room(for: weekend).phase == .loaded }
        roster.leaveGroup()
        roster.mark(weekend, unread: true)
        let place = roster.groupState.seen(weekend.id)
        // Still owed as it goes from the list, as the gateway says it has not ended.
        _ = try await ask(pretend, "hide-group?room=room-weekend")
        roster.refreshGroups()
        try await soon("it is gone from the list") { !roster.groups.contains { $0.id == weekend.id } }
        try await settled(roster)
        // Nor once it is saved, on a list read after.
        roster.refreshGroups()
        try await soon("the list is read") { roster.groupState.listing == nil }
        try await settled(roster)
        let notes = GroupNotes(.object(try await ours(on: direct)))
        #expect(notes.read[weekend.id] == place)
        #expect(notes.unread[weekend.id] != nil)

        _ = try await ask(pretend, "hide-group?room=room-weekend&show=1")
        roster.refreshGroups()
        try await soon("it is back") { roster.groups.contains { $0.id == weekend.id } }
        #expect(roster.groupState.seen(weekend.id) == place)
        #expect(roster.isUnread(weekend))
        // Deleted elsewhere now, it is let go of.
        _ = try await direct.request("groups.disband", .object(["room_id": .string(weekend.id), "cancel_id": .string("c")]))
        roster.refreshGroups()
        try await soon("it is let go of") { GroupNotes(.object(try await ours(on: direct))).ids == ["room-reading"] }
        #expect(!roster.groupState.unsaved.ids.contains(weekend.id))
        await direct.disconnect()
    }

    // MARK: From what each device kept

    /// What an earlier version kept on this device goes to the gateway once and leaves the device.
    @Test func whatWasKeptOnTheDeviceIsCarriedOver() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let device = Device()
        device.defaults.set(["room-weekend": 1], forKey: "groups.seen.\(pretend.address)")
        device.defaults.set(["room-reading"], forKey: "groups.unread.\(pretend.address)")
        let roster = try await withGroups(pretend.address, on: device)
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        let reading = try #require(roster.groups.first { $0.id == "room-reading" })
        #expect(roster.groupState.seen(weekend.id) == 1)
        // Its log is read in before its dot is sure.
        try await soon("its dot") { roster.isUnread(weekend) }
        #expect(roster.isUnread(reading))
        try await settled(roster)
        #expect(device.groupKeys.isEmpty)
        // Another device, which kept nothing, has it.
        let phone = Device()
        let other = try await withGroups(pretend.address, on: phone)
        try await soon("its dot there") { other.isUnread(weekend) }
        #expect(other.isUnread(reading))
    }

    /// The line over what is new in a group goes by what was carried over, before and after it
    /// is saved, and on a device that kept nothing by what the first then read.
    @Test func theNewLineGoesByWhatWasCarriedOver() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let device = Device()
        device.defaults.set(["room-weekend": 1], forKey: "groups.seen.\(pretend.address)")
        let roster = try await withGroups(pretend.address, on: device)
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(weekend)
        let room = roster.room(for: weekend)
        try await soon("its log") { room.phase == .loaded }
        #expect(roster.readMarkWhenShown(weekend) == 1)
        #expect(room.firstSaid(after: 1) != nil)
        // Read by now, and saved: the line goes by how it was when turned to.
        try await settled(roster)
        #expect(roster.groupState.held.read["room-weekend"] == room.lastSeq)
        #expect(roster.readMarkWhenShown(weekend) == 1)

        let other = try await withGroups(pretend.address, on: Device())
        other.show(weekend)
        #expect(other.readMarkWhenShown(weekend) == room.lastSeq)
    }

    /// What another device read while a group was off this one's screen is not new here when
    /// it is back; what was said after that is.
    @Test func theNewLineGoesByWhatAnotherDeviceReadMeanwhile() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let (mac, phone) = (Device(), Device())
        let here = try await withGroups(pretend.address, on: mac)
        let there = try await withGroups(pretend.address, on: phone)
        let group = try #require(here.groups.first { $0.id == "room-weekend" })
        here.show(group)
        let room = here.room(for: group)
        try await soon("its log") { room.phase == .loaded }
        let first = room.lastSeq
        // As when the window goes to Chats.
        here.leftScreen(group)
        here.appMode = .chats

        func say(_ words: String) async throws {
            let before = room.lastSeq
            there.room(for: group).draft = words
            there.send(in: group)
            try await soon("the answer to \(words)") { room.firstSaid(after: before) != nil && !room.status.isWorking }
        }
        there.show(group)
        try await say("@garden what needs doing before we go?")
        let answered = room.lastSeq
        try await soon("the phone read it") { there.groupState.seen(group.id) ?? 0 >= answered }
        there.leaveGroup()
        let read = try #require(there.groupState.seen(group.id))
        try await settled(there)
        try await say("@garden and after that?")
        #expect(room.lastSeq > read)

        here.cameToFront()
        try await soon("it is heard of here") { here.groupState.seen(group.id) ?? 0 >= read }
        here.appMode = .bots
        here.groupBackInSight()
        #expect(here.readMarkWhenShown(group) == read)
        #expect(room.firstSaid(after: read) != room.firstSaid(after: first))
        // It counts as read by now, and the line stays by how it was when it came back.
        #expect(here.groupState.seen(group.id) == room.lastSeq)

        // Turned to afresh, by what is known then.
        here.selectedID = here.bots.last?.id
        here.show(group)
        #expect(here.readMarkWhenShown(group) == room.lastSeq)
    }

    /// Not yet saved when the app goes, it is found by the next run, by the gateway's own id:
    /// a Mac and a phone, or one device at home and away, reach one gateway by different addresses.
    @Test func whatIsStillToBeSavedIsKeptByTheGatewaysIdWhateverItsAddress() async throws {
        let pretend = try await Pretend(whenBusy: "groups-not-kept")
        let device = Device()
        device.defaults.set(["room-weekend": 1], forKey: "groups.seen.\(pretend.address)")
        let id = try #require(try await ask(pretend, "status")["install_id"]?.stringValue)
        let first = try await withGroups(pretend.address, on: device)
        let reading = try #require(first.groups.first { $0.id == "room-reading" })
        first.mark(reading, unread: true)
        #expect(device.groupKeys == ["groups.unsaved.\(id)"])
        let again = try await withGroups("localhost:\(pretend.port)", on: device)
        #expect(again.gatewayAddress != first.gatewayAddress)
        #expect(again.groupState.seen("room-weekend") == 1)
        #expect(again.isUnread(reading))
    }

    /// A gateway that gives no id is known by its address, as before.
    @Test func aGatewayWithNoIdIsKnownByItsAddress() async throws {
        let pretend = try await Pretend(whenBusy: "groups-no-revisions")
        let device = Device()
        let roster = try await withGroups(pretend.address, on: device)
        #expect(roster.groupState.gateway == roster.gatewayAddress)
        // And it keeps notes, only without revisions.
        roster.mark(try #require(roster.groups.first), unread: true)
        try await settled(roster)
        #expect(device.groupKeys.isEmpty)
    }

    /// A gateway that will not keep our notes: everything works as it did, on this device, and
    /// the gateway is asked once.
    @Test(arguments: ["groups-not-kept", "groups-no-edits"])
    func aGatewayThatKeepsNoNotesLeavesThemOnTheDevice(mode: String) async throws {
        let pretend = try await Pretend(whenBusy: mode)
        let device = Device()
        let roster = try await withGroups(pretend.address, on: device)
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.mark(weekend, unread: true)
        try await soon("the gateway has refused") { roster.mainNotesRefused }
        // Nothing the person asked of a bot was refused, so nothing is put away.
        #expect(!roster.cannotEditBots)
        #expect(roster.isUnread(weekend))
        roster.saveMainNotes(after: .zero)
        #expect(roster.mainNotesSaving == nil)
        let again = try await withGroups(pretend.address, on: device)
        #expect(again.isUnread(weekend))
        again.show(weekend)
        #expect(!again.isUnread(weekend))
        let third = try await withGroups(pretend.address, on: device)
        #expect(!third.isUnread(weekend))
        #expect(third.groupState.seen(weekend.id) == again.groupState.seen(weekend.id))
    }

    // MARK: The gateway's name

    private func connected(_ pretend: Pretend, on device: Device) async throws -> RosterModel {
        let roster = RosterModel(store: device.store, readsEnvironment: false, modeDefaults: device.defaults)
        await roster.load()
        if roster.phase == .needsSetup { try #require(await roster.setUp(address: pretend.address, token: "demo") == nil) }
        return roster
    }

    @Test func aNameForTheGatewayShowsOnEveryDevice() async throws {
        let pretend = try await Pretend()
        let (mac, phone) = (Device(), Device())
        let a = try await connected(pretend, on: mac)
        let b = try await connected(pretend, on: phone)
        a.nameGateway("  Moonbase ")
        #expect(a.gatewayNickname == "Moonbase")
        try await soon("it is saved") { mac.store.nicknameStanding == .gateways }
        _ = await b.refreshBots()
        #expect(b.gatewayNickname == "Moonbase")
        // Shown before the gateway answers, the next time.
        #expect(RosterModel(store: phone.store, readsEnvironment: false).gatewayNickname == "Moonbase")
        // Taken away on one, it goes from the other.
        b.nameGateway("")
        #expect(b.gatewayNickname == nil)
        try await soon("it is taken away") { phone.store.nicknameStanding == .gateways }
        _ = await a.refreshBots()
        #expect(a.gatewayNickname == nil)
        let direct = try await client(pretend)
        #expect(try await ours(on: direct)[Bot.gatewayNameKey] == nil)
        await direct.disconnect()
    }

    /// From when each device kept its own: the first to connect gives its name, and another's gives way.
    @Test func aNameKeptOnTheDeviceIsCarriedOverUnlessTheGatewayHasOne() async throws {
        let pretend = try await Pretend()
        let (mac, phone) = (Device(), Device())
        let a = try await connected(pretend, on: mac)
        mac.store.setNickname("Moonbase")
        _ = await a.refreshBots()
        #expect(a.gatewayNickname == "Moonbase")
        try await soon("it is saved") { mac.store.nicknameStanding == .gateways }
        let b = try await connected(pretend, on: phone)
        phone.store.setNickname("The box upstairs")
        _ = await b.refreshBots()
        #expect(b.gatewayNickname == "Moonbase")
        #expect(phone.store.nickname == "Moonbase")
        // A pairing code's name changes nothing either.
        b.nameGateway(ifUnnamed: "Somewhere")
        #expect(b.gatewayNickname == "Moonbase")
    }

    /// Given while the gateway could not be told, a name stays here and is told it when it can be.
    @Test func aNameThatCouldNotBeSavedIsSavedLater() async throws {
        let pretend = try await Pretend()
        let device = Device()
        let roster = try await connected(pretend, on: device)
        let direct = try await client(pretend)
        // Any first save of the bots' readings is done with.
        try await soon("the first reading is noted") { try await ours(on: direct)["read"] != nil }
        _ = try await ask(pretend, "overtake?bot=default&n=1000")
        roster.mainNotesRetry = .milliseconds(300)
        roster.nameGateway("Moonbase")
        try await soon("the save has failed") { try await ask(pretend, "status")["overtaken"]?.numberValue ?? 0 > Double(RosterModel.notesTries) }
        #expect(roster.gatewayNickname == "Moonbase")
        #expect(device.store.nicknameStanding == .asked)
        _ = await roster.refreshBots()
        #expect(roster.gatewayNickname == "Moonbase")
        _ = try await ask(pretend, "overtake?bot=default&n=0")
        // With nothing more being done here.
        try await soon("it is saved") { try await ours(on: direct)[Bot.gatewayNameKey] == .string("Moonbase") }
        await direct.disconnect()
    }

    @Test func whatTheMainBotIsNotThereForIsSavedWhenItIs() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let device = Device()
        let roster = try await connected(pretend, on: device)
        try await soon("the groups are listed") { roster.offersGroups && !roster.groups.isEmpty }
        try await settled(roster)
        let weekend = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.mark(weekend, unread: true)
        #expect(roster.mainNotesSaving != nil)
        // Left out of a reading of the roster before the save is made.
        _ = try await ask(pretend, "hide-bot?bot=default")
        await roster.refreshBots()
        #expect(roster.mainBot == nil)
        try await soon("the save is made") { roster.mainNotesSaving == nil }
        #expect(roster.groupState.unsaved.marks[weekend.id] != nil)
        roster.nameGateway("Attic")
        #expect(device.store.nicknameStanding == .asked)

        _ = try await ask(pretend, "hide-bot?bot=default&show=1")
        await roster.refreshBots()
        try await settled(roster)
        let direct = try await client(pretend)
        let notes = try await ours(on: direct)
        #expect(GroupNotes(.object(notes)).unread[weekend.id] != nil)
        #expect(Bot.gatewayName(in: .object(notes)) == "Attic")
        await direct.disconnect()
    }

    @Test func aGatewayThatKeepsNoNotesIsNamedOnTheDevice() async throws {
        let pretend = try await Pretend(whenBusy: "not-kept")
        let device = Device()
        let roster = try await connected(pretend, on: device)
        roster.nameGateway("Moonbase")
        try await soon("the gateway has refused") { roster.mainNotesRefused }
        _ = await roster.refreshBots()
        #expect(roster.gatewayNickname == "Moonbase")
        #expect(!roster.cannotEditBots)
        #expect(try await connected(pretend, on: device).gatewayNickname == "Moonbase")
    }

    /// One given by `HERMES_URL` is not named, here or by what another device called it.
    @Test func aGatewayGivenFromOutsideIsNotNamed() async throws {
        let pretend = try await Pretend()
        let (mac, phone) = (Device(), Device())
        let named = try await connected(pretend, on: mac)
        named.nameGateway("Moonbase")
        try await soon("it is saved") { mac.store.nicknameStanding == .gateways }
        let given = await open(pretend.address, on: phone)
        #expect(given.gatewayNickname == nil)
        given.nameGateway("Other")
        given.nameGateway(ifUnnamed: "Other")
        #expect(given.gatewayNickname == nil)
        #expect(given.mainNotesSaving == nil)
        #expect(named.mainBot?.gatewayName == "Moonbase")
    }
}
