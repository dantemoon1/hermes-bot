import Foundation
import HermesKit
import HermesBotUI
import Testing
@testable import HermesBotCore
import PretendGateway

/// What the phone and the Mac both say of a group's seats and work, from the shared model.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct GroupLineTests {
    private func soon(_ what: String, within seconds: Double = 10, _ isSo: () -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(seconds)
        while !isSo() {
            try #require(Date.now < deadline, "Still waiting after \(seconds) seconds: \(what)")
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    @Test func aGroupDestinationWaitsForTheFirstListOnEachConnection() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let suite = "GroupLineTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        let state = roster.groupState
        #expect(state.awaitingGroupList)
        await roster.load()
        try await soon("the first list") { !state.awaitingGroupList }
        #expect(roster.groups.contains { $0.id == "room-weekend" })
        state.listedOnce = false
        #expect(state.awaitingGroupList)
        state.reset()
        #expect(state.awaitingGroupList)
        state.phase = .unsupported
        #expect(!state.awaitingGroupList)
    }

    @Test func reloadBeforeSubmissionLeavesAnExplicitRetryWithTheSameFilesAndID() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let suite = "GroupLineTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        try await soon("the groups") { !roster.groups.isEmpty }
        let group = try #require(roster.groups.first { $0.id == "room-weekend" })
        let room = roster.room(for: group)
        try await soon("the log") { room.phase == .loaded }
        let file = PickedFile(name: "notes.txt", data: Data("hello".utf8), type: "text/plain", isPicture: false)
        room.attachments = [file]
        room.draft = "@garden lost receipt"
        var outcomes: [Bool] = []
        room.shareReview = ShareReview(begin: {}, finish: { outcomes.append($0) })
        var accepted = 0
        roster.send(in: group) { accepted += 1 }
        let id = try #require(room.sending.first?.id)
        room.draft = "next"
        // A full reload advances the connection generation before the send task runs.
        await roster.load()
        try await soon("the interrupted send") { room.outgoing(id)?.going == .refused }
        #expect(room.outgoing(id)?.picked == [file])
        #expect(outcomes.isEmpty)
        #expect(accepted == 0)
        #expect(room.draft == "next")
        #expect(room.attachments.isEmpty)
        // The explicit retry itself loses the socket after acceptance. A retry of
        // this event id still makes one message, with one copy of the file.
        roster.deliver(id, in: group) { accepted += 1 }
        try await soon("the accepted message") { room.sending.isEmpty }
        let matches = room.events.filter { $0.kind == "message.user" && $0.payload["thread_id"]?.stringValue == id }
        try #require(matches.count == 1)
        #expect(outcomes == [true])
        #expect(accepted == 1)
        #expect(matches.first?.files.map(\.name) == ["notes.txt"])
        #expect(room.draft == "next")
        #expect(room.attachments.isEmpty)
    }

    @Test func seatsWorkAndTurnsAreSaidByName() async throws {
        let pretend = try await Pretend(whenBusy: "groups-more")
        let suite = "GroupLineTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // Its own defaults, so how far groups were read is not written to the host's.
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        try await soon("the groups are listed") { roster.offersGroups && !roster.groups.isEmpty }
        let group = try #require(roster.groups.first)
        #expect(roster.listedGroup(group.id) == group)
        #expect(roster.listedGroupIDs.contains(group.id))
        #expect(!roster.isDeleting(group))

        let seat = try #require(group.members.first)
        #expect(roster.name(ofMember: seat.id, in: group) == roster.name(of: seat))
        #expect(roster.name(ofMember: "nobody", in: group) == "nobody")
        if let bot = roster.bot(in: seat) {
            #expect(roster.look(ofMember: seat.id, in: group) == roster.look(for: bot))
        }

        let name = roster.name(of: seat)
        let room = GroupRoom(id: group.id)
        #expect(roster.teamProgress(in: group, room: room) == nil)
        room.status = GroupStatus(work: [.init(memberID: seat.id, status: "queued")])
        let began = try #require(room.workBegan)
        let queued = WorkStep(member: name, title: "Up next", queued: true)
        #expect(roster.teamProgress(in: group, room: room) ==
                WorkProgress(began: began, team: name + " is up next", queued: true, steps: [queued]))
        if group.members.count > 1 {
            let other = group.members[1]
            let active = roster.name(of: other)
            room.status = GroupStatus(work: [.init(memberID: seat.id, status: "queued"),
                                             .init(memberID: other.id, status: "running", tool: "terminal")])
            let steps = [WorkStep(member: active, title: "Terminal"), queued]
            #expect(roster.teamProgress(in: group, room: room) == WorkProgress(began: began, team: active, steps: steps))
            room.isStopping = true
            #expect(roster.teamProgress(in: group, room: room) ==
                    WorkProgress(began: began, stopping: true, team: active, steps: steps))
        }
    }

    /// A list read while a group is being deleted keeps it for the screen showing it, so a
    /// refusal can be said there, and keeps it out of what is listed.
    @Test func aGroupBeingDeletedStaysForItsScreenUntilAnswered() async throws {
        let pretend = try await Pretend(whenBusy: "groups-more")
        let suite = "GroupLineTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        try await soon("the groups are listed") { roster.offersGroups && !roster.groups.isEmpty }
        let group = try #require(roster.groups.first)
        roster.groupState.deleting.insert(group.id)
        roster.refreshGroups()
        try await soon("the list is read again") { roster.groupState.listing == nil }
        #expect(roster.listedGroup(group.id) != nil)
        #expect(roster.listedGroupIDs.contains(group.id))
        #expect(!roster.groups.contains { $0.id == group.id })
        #expect(roster.isDeleting(group))
        roster.groupState.deleting.remove(group.id)
    }

    @Test func aGroupOnScreenIsPutAwayByLeaving() async throws {
        let pretend = try await Pretend(whenBusy: "groups-more")
        let suite = "GroupLineTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // Its own defaults, so how far groups were read is not written to the host's.
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        try await soon("the groups are listed") { roster.offersGroups && !roster.groups.isEmpty }
        let group = try #require(roster.groups.first)
        roster.show(group)
        #expect(roster.showingGroup?.id == group.id)
        roster.leaveGroup()
        #expect(roster.showingGroup == nil)
    }

    /// The NEW line goes above the first thing a bot said after where the group was read to,
    /// passing over the person's own words and the log's bookkeeping.
    @Test func theFirstThingABotSaidAfterAPlaceIsFound() {
        let room = GroupRoom(id: "g")
        func said(_ seq: Int, by kind: String, _ text: String) -> GroupEvent {
            GroupEvent(seq: seq, id: "e\(seq)", kind: kind == "user" ? "message.user" : "message.member", actorKind: kind, actorID: kind == "user" ? "me" : "seat", payload: .object(["text": .string(text)]))
        }
        room.take([
            said(1, by: "member", "old"),
            said(2, by: "user", "mine"),
            GroupEvent(seq: 3, id: "e3", kind: "room.routed", actorKind: "gateway", actorID: "", payload: .object([:])),
            said(4, by: "member", ""),
            said(5, by: "member", "new"),
            said(6, by: "member", "newer"),
        ])
        #expect(room.firstSaid(after: 1) == "member-e5")
        #expect(room.firstSaid(after: 0) == "member-e1")
        #expect(room.firstSaid(after: 6) == nil)
        #expect(room.items.contains { $0.id == "member-e5" })
        // A new quiet line goes with what follows it; one already read does not.
        room.take([
            GroupEvent(seq: 7, id: "e7", kind: "turn.failed", actorKind: "member", actorID: "seat", payload: .object([:])),
            said(8, by: "member", "newest"),
        ])
        #expect(room.firstSaid(after: 6) == "line-e7")
        #expect(room.firstSaid(after: 7) == "member-e8")
    }

    /// How far a group was read is noted as it is turned to, before looking at it moves
    /// that on, and a group never read before has nothing new.
    @Test func theReadPlaceIsKeptFromWhenAGroupWasTurnedTo() async throws {
        let pretend = try await Pretend(whenBusy: "groups-more")
        let suite = "GroupLineTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        try await soon("the groups are listed") { roster.offersGroups && !roster.groups.isEmpty }
        let group = try #require(roster.groups.first)
        roster.groupState.held = GroupNotes()
        roster.groupState.unsaved = GroupNotes.Change()
        roster.show(group)
        #expect(roster.readMarkWhenShown(group) == nil)
        try await soon("the group is read") { roster.room(for: group).phase == .loaded }
        roster.leaveGroup()
        roster.groupState.held = GroupNotes()
        roster.groupState.unsaved = GroupNotes.Change()
        roster.groupState.note(group.id, seenThrough: 1)
        roster.show(group)
        roster.looked(at: group)
        #expect(roster.readMarkWhenShown(group) == 1)
    }

    /// A bot's face and name are said over the first of a run of its messages, and over the
    /// one the NEW line stands above.
    @Test func aBotsNameIsSaidOnceForARunAndUnderTheNewLine() {
        func seat(_ id: String) -> GroupMember { GroupMember(id: id, profile: id, handle: id) }
        let group = GroupChat(id: "g", name: "Group", members: [seat("garden"), seat("trips")])
        func said(_ id: String, by bot: String, _ text: String = "Done.") -> GroupItem {
            .member(id: id, memberID: bot, text: text, blocks: [], files: [])
        }
        let first = said("a", by: "garden"), second = said("b", by: "garden")
        #expect(!first.goesOn(from: nil, newFrom: nil, in: group))
        #expect(second.goesOn(from: first, newFrom: nil, in: group))
        #expect(second.goesOn(from: first, newFrom: "a", in: group))
        #expect(!second.goesOn(from: first, newFrom: second.id, in: group))
        #expect(!said("c", by: "trips").goesOn(from: second, newFrom: nil, in: group))
        #expect(!said("d", by: "garden", "@trips your turn").goesOn(from: second, newFrom: nil, in: group))
        #expect(!second.goesOn(from: .line(id: "l", text: "Stopped"), newFrom: nil, in: group))
    }

    /// The NEW line in a group waits for its log to be read since it was turned to: the list
    /// may not say yet that there is more than was read before.
    @Test func aGroupsNewLineWaitsForItsLog() async throws {
        // No word comes from this gateway when a group moves.
        let pretend = try await Pretend(whenBusy: "groups-unheard")
        let suites = (0..<2).map { _ in "GroupLineTests-\(UUID().uuidString)" }
        let devices = suites.map { UserDefaults(suiteName: $0)! }
        defer { for (defaults, suite) in zip(devices, suites) { defaults.removePersistentDomain(forName: suite) } }
        let here = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: devices[0])
        let there = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: devices[1])
        await here.load()
        await there.load()
        try await soon("the groups are listed") { !here.groups.isEmpty && !there.groups.isEmpty }
        let group = try #require(here.groups.first { $0.id == "room-weekend" })
        let room = here.room(for: group)
        here.show(group)
        var line = GroupNewLine()
        line.place(in: group, of: here)
        #expect(!here.isReadSinceShown(group))
        try await soon("its log") { here.isReadSinceShown(group) }
        let read = room.lastSeq
        here.leaveGroup()
        #expect(!here.isReadSinceShown(group))

        there.show(group)
        there.room(for: group).draft = "@garden what needs doing before we go?"
        there.send(in: group)
        try await soon("Garden answers there") { there.room(for: group).firstSaid(after: read) != nil }

        // As its screen does: placed as soon as it may be, and once.
        here.show(group)
        line = GroupNewLine()
        line.place(in: group, of: here)
        #expect(line.from == nil)
        #expect(!here.isReadSinceShown(group))
        try await soon("its log again") { here.isReadSinceShown(group) }
        line.place(in: group, of: here)
        #expect(line.from != nil)
        #expect(line.from == room.firstSaid(after: read))
    }
}
