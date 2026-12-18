import Foundation
import HermesKit
import Testing
@testable import HermesBotCore
import PretendGateway

/// An approval answered in a group goes from the screen at once and does not come back on
/// the word of a reading that is older than the answer.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct GroupApprovalTests {
    private func approval(_ request: String) -> GroupApproval {
        GroupApproval(memberID: "garden", taskID: "t", generation: 1, requestID: request, command: "ls", description: "")
    }

    private func soon(_ what: String, within seconds: Double = 10, _ isSo: () -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(seconds)
        while !isSo() {
            try #require(Date.now < deadline, "Still waiting after \(seconds) seconds: \(what)")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func aReadingFromBeforeTheAnswerSettledDoesNotBringItBack() {
        let room = GroupRoom(id: "room")
        let (first, second) = (approval("a1"), approval("a2"))
        let start = ContinuousClock.now
        room.take(GroupStatus(approvals: [first]), begun: start)
        #expect(room.status.approvals == [first])

        room.noteAnswered(first.id, now: start + .seconds(1))
        #expect(room.status.approvals.isEmpty)
        // Begun before the answer, and just after it: neither puts it up again. Another
        // question of the same bot's is shown all the same.
        room.take(GroupStatus(approvals: [first]), begun: start)
        #expect(room.status.approvals.isEmpty)
        room.take(GroupStatus(approvals: [first, second]), begun: start + .seconds(2))
        #expect(room.status.approvals == [second])
    }

    @Test func oneStillAskedOnceTheAnswerHasSettledIsShown() {
        let room = GroupRoom(id: "room")
        let first = approval("a1")
        let start = ContinuousClock.now
        room.noteAnswered(first.id, now: start)
        room.take(GroupStatus(approvals: [first]), begun: start + GroupRoom.answerSettles)
        #expect(room.status.approvals == [first])
    }

    /// The gateway lists it for a while after taking the answer, as Hermes can.
    @Test(arguments: ["", " lingers"]) func anAnsweredCardDoesNotComeBack(_ how: String) async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let suite = "GroupApprovalTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        try await soon("the groups") { !roster.groups.isEmpty }
        let group = try #require(roster.groups.first { $0.id == "room-weekend" })
        roster.show(group)
        let room = roster.room(for: group)
        try await soon("its log") { room.phase == .loaded }
        room.draft = "@garden ask me approve\(how)"
        roster.send(in: group)
        try await soon("the approval") { !room.status.approvals.isEmpty }
        let asked = try #require(room.status.approvals.first)

        let other = GroupApproval(memberID: asked.memberID, taskID: asked.taskID, generation: asked.generation,
                                  requestID: asked.requestID, command: "ls", description: "")
        roster.answer(other, in: group, allow: true)
        #expect(room.answering.isEmpty)
        // A cached card from a different connection has to match the gateway too, even
        // when its id has not changed. The fake would accept it on id alone.
        room.statusClient = nil
        room.status.approvals = [other]
        roster.answer(other, in: group, allow: true)
        try await soon("the current command") { room.answering.isEmpty && room.status.approvals == [asked] }
        roster.answer(asked, in: group, allow: true)
        roster.answer(asked, in: group, allow: false)
        #expect(room.answering.contains(asked.id))
        try await soon("the answer taken") { room.answering.isEmpty }
        #expect(room.problem == nil)
        // Even if the gateway still lists it, a delayed tap must not answer it again.
        roster.answer(asked, in: group, allow: false)
        #expect(room.answering.isEmpty)
        // Never on screen again, from the moment it can be answered again.
        for _ in 0..<200 {
            #expect(room.status.approvals.isEmpty)
            #expect(!roster.isWaiting(group))
            try await Task.sleep(for: .milliseconds(10))
        }
        try await soon("the bots to finish") { !room.status.isWorking }
    }

    @Test func comingToTheFrontRechecksAnUnselectedGroupsApprovalWithoutANewLogEntry() async throws {
        let pretend = try await Pretend(whenBusy: "groups")
        let suite = "GroupApprovalTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let roster = RosterModel(gateway: (pretend.address, "demo"), modeDefaults: defaults)
        await roster.load()
        try await soon("the groups") { !roster.groups.isEmpty }
        let group = try #require(roster.groups.first { $0.id == "room-weekend" })
        let room = roster.room(for: group)
        try await soon("the first reading") { room.phase == .loaded && room.reading == nil }
        let previous = approval("gone")
        room.status.approvals = [previous]
        let through = room.lastSeq
        roster.cameToFront()
        try await soon("the stale approval to clear", within: 2.5) { !roster.isWaiting(group) }
        #expect(room.lastSeq == through)
        roster.answer(previous, in: group, allow: true)
        #expect(room.answering.isEmpty)
    }
}
