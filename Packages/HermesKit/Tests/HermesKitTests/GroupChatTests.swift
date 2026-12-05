import Foundation
import Testing
@testable import HermesKit

@Suite(.serialized, .timeLimit(.minutes(2)))
struct GroupChatTests {
    private func until(_ what: String, _ done: () async throws -> Bool) async throws {
        for _ in 0..<100 {
            if try await done() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Timed out waiting for \(what)")
    }

    @Test func aGatewayWithoutGroupChatsSaysSo() async throws {
        let gw = try await RegularChatTests.PretendGateway()
        let client = try await gw.connectedClient()
        await #expect(throws: GatewayError.unsupported(method: "groups.capabilities")) { try await client.groupSupport() }
        await client.disconnect()
    }

    @Test func groupsAreListedWithTheirMembersAndLog() async throws {
        let gw = try await RegularChatTests.PretendGateway(mode: "groups")
        let client = try await gw.connectedClient()
        let support = try await client.groupSupport()
        #expect(support.runsGroups)
        #expect(support.seatable == ["default", "garden", "books", "trips"])

        let groups = try await client.groupChats()
        #expect(groups.map(\.name) == ["Weekend plans", "Book club"])
        let weekend = try #require(groups.first)
        #expect(weekend.members.map(\.profile) == ["default", "garden", "trips"])
        #expect(weekend.members.first?.handle == "hermes")
        #expect(weekend.latestSeq == 4)

        let events = try await client.groupEvents(weekend.id)
        #expect(events.map(\.kind) == ["message.user", "message.member", "message.member", "message.member"])
        #expect(events[1].memberID == "garden")
        #expect(events[0].text.hasPrefix("We're away"))
        #expect(try await client.groupEvents(weekend.id, after: 3).map(\.seq) == [4])
        await client.disconnect()
    }

    @Test func whatIsSaidInAGroupIsAnsweredByItsBotsAndSaidOnce() async throws {
        let gw = try await RegularChatTests.PretendGateway(mode: "groups")
        let client = try await gw.connectedClient()
        let sent = try await client.say("@garden what needs doing?", inGroup: "room-weekend", eventID: "m1")
        #expect(sent?.kind == "message.user")
        // Asked again with the same id, it is not said twice.
        #expect(try await client.say("@garden what needs doing?", inGroup: "room-weekend", eventID: "m1")?.seq == sent?.seq)
        try await until("the bot named to answer") {
            try await client.groupEvents("room-weekend", after: 5).contains { $0.kind == "message.member" && $0.memberID == "garden" }
        }
        try await until("the group to go quiet") { try await !client.groupState("room-weekend").status.isWorking }
        // Only the bot named answered.
        #expect(try await client.groupEvents("room-weekend", after: 5).filter { $0.kind == "message.member" }.map(\.memberID) == ["garden"])
        await client.disconnect()
    }

    @Test func aBotsLeaveInAGroupIsAskedAndAnswered() async throws {
        let gw = try await RegularChatTests.PretendGateway(mode: "groups")
        let client = try await gw.connectedClient()
        try await client.say("ask me approve @hermes", inGroup: "room-weekend", eventID: "m2")
        var approval: GroupApproval?
        try await until("leave to be asked") {
            approval = try await client.groupState("room-weekend").status.approvals.first
            return approval != nil
        }
        #expect(approval?.memberID == "default")
        #expect(approval?.command == "rm -rf ~/garden/old-plans")
        try await client.answer(try #require(approval), inGroup: "room-weekend", allow: false)
        try await until("the turn to fail") {
            try await client.groupEvents("room-weekend", after: 4).contains { $0.kind == "turn.failed" }
        }
        await client.disconnect()
    }

    @Test func aGroupIsMadeRenamedStoppedAndDeleted() async throws {
        let gw = try await RegularChatTests.PretendGateway(mode: "groups")
        let client = try await gw.connectedClient()
        let bots = try await client.allBots()
        let seats = bots.filter { ["default", "books"].contains($0.id) }.map { GroupMember.seat(for: $0, among: bots) }
        let made = try await client.makeGroup(id: "room-new", name: "Shelf", members: seats)
        #expect(made.members.map(\.handle) == ["hermes", "books"])
        // Asked again with the same id, no second group is made.
        _ = try await client.makeGroup(id: "room-new", name: "Shelf", members: seats)
        #expect(try await client.groupChats().filter { $0.name == "Shelf" }.count == 1)

        #expect(try await client.renameGroup("room-new", to: "Bookshelf")?.name == "Bookshelf")
        try await client.say("slow one", inGroup: "room-new", eventID: "m3")
        try await until("the bots to start") { try await client.groupState("room-new").status.isWorking }
        try await client.stopGroup("room-new")
        #expect(try await !client.groupState("room-new").status.isWorking)

        try await client.deleteGroup("room-new")
        #expect(try await !client.groupChats().contains { $0.id == "room-new" })
        await client.disconnect()
    }
}

@Test func leaveIsOfferedOnlyForARequestThatShowsWhatItWouldDoAndOffersIt() throws {
    func approval(_ inner: String) throws -> GroupApproval? {
        let json = #"{"kind":"approval","member_id":"garden","task_id":"t","execution_generation":1,"request_id":"r1","approval":\#(inner)}"#
        return GroupApproval(try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)))
    }
    #expect(try approval(#"{"command":"ls","choices":["once","deny"]}"#)?.canAllow == true)
    // Hermes names the choices of every request: none named offers no leave.
    #expect(try approval(#"{"command":"ls","description":"list"}"#)?.canAllow == false)
    #expect(try approval(#"{"command":"ls","choices":[]}"#)?.canAllow == false)
    #expect(try approval(#"{"command":"ls","choices":["once"]}"#)?.offersDeny == false)
    #expect(try approval(#"{"command":"ls"}"#)?.offersDeny == true)
    // Hermes offers deny alone: no Allow once, though it can be read.
    #expect(try approval(#"{"command":"ls","choices":["deny"]}"#)?.canAllow == false)
    // A tool's label stands for its description; alone it shows nothing.
    #expect(try approval(#"{"command":"<write_file> (…)","description":"Write a file","choices":["once","deny"]}"#)?.canAllow == true)
    #expect(try approval(#"{"command":"<write_file> (…)","description":""}"#)?.canAllow == false)
    #expect(try approval(#"{"command":"","description":"something"}"#)?.canAllow == false)
    // What is shown is another request's.
    #expect(try approval(#"{"command":"ls","request_id":"r2"}"#)?.canAllow == false)
    #expect(try approval(#"{"command":"ls","request_id":"r1","prompt_id":"r1","choices":["once","deny"]}"#)?.canAllow == true)
}

struct GroupMentionTests {
    private let group = GroupChat(id: "g", name: "Weekend", members: [
        GroupMember(id: "default", profile: "default", handle: "hermes", displayName: "Hermes"),
        GroupMember(id: "garden", profile: "garden", handle: "garden", displayName: "Garden"),
        GroupMember(id: "books", profile: "books", handle: "books", displayName: "Reading List"),
    ])

    @Test func aNameBeingTypedIsReadOnlyAtTheEndAfterASpaceOrTheStart() {
        #expect(GroupMention.typing(in: "@") == "")
        #expect(GroupMention.typing(in: "@gar") == "gar")
        #expect(GroupMention.typing(in: "ask @gar") == "gar")
        #expect(GroupMention.typing(in: "ask\n@") == "")
        #expect(GroupMention.typing(in: "mail me@gar") == nil)
        #expect(GroupMention.typing(in: "@garden what") == nil)
        #expect(GroupMention.typing(in: "nothing") == nil)
        #expect(GroupMention.typing(in: "@gar!") == nil)
        // A handle may hold a dot, so one typed does not close the menu.
        #expect(GroupMention.typing(in: "@garden.o") == "garden.o")
        #expect(GroupMention.typing(in: "@.x") == nil)
    }

    @Test func choicesAnswerToTheHandleOrTheNameAndEveryoneComesLast() {
        let name: (GroupMember) -> String = { $0.displayName }
        #expect(GroupMention.choices(for: "", in: group, name: name) == ["hermes", "garden", "books", "all"])
        #expect(GroupMention.choices(for: "g", in: group, name: name) == ["garden"])
        #expect(GroupMention.choices(for: "read", in: group, name: name) == ["books"])
        #expect(GroupMention.choices(for: "a", in: group, name: name) == ["all"])
        #expect(GroupMention.choices(for: "every", in: group, name: name) == ["all"])
        #expect(GroupMention.choices(for: "zz", in: group, name: name).isEmpty)
    }

    @Test func aChosenNameTakesThePlaceOfWhatWasTyped() {
        #expect(GroupMention.finish("ask @gar", with: "garden") == "ask @garden ")
        #expect(GroupMention.finish("@", with: "all") == "@all ")
        #expect(GroupMention.finish("no name here", with: "garden") == "no name here")
    }

    @Test func aMessageThatOpensByNamingAnotherBotIsSaidToIt() {
        #expect(GroupMention.addressed(by: "@garden good to hear", in: group, from: "books")?.id == "garden")
        #expect(GroupMention.addressed(by: "  @Garden, yes", in: group, from: "books")?.id == "garden")
        // As Hermes reads a name: a colon or a full stop straight after is part of it.
        #expect(GroupMention.addressed(by: "@garden: yes", in: group, from: "books") == nil)
        #expect(GroupMention.addressed(by: "@garden. Yes", in: group, from: "books") == nil)
        // Not itself, not a bot outside the group, and not a name further in.
        #expect(GroupMention.addressed(by: "@books noted", in: group, from: "books") == nil)
        #expect(GroupMention.addressed(by: "@trips hello", in: group, from: "books") == nil)
        #expect(GroupMention.addressed(by: "thanks @garden", in: group, from: "books") == nil)
        #expect(GroupMention.addressed(by: "@gardening tips", in: group, from: "books") == nil)
    }

    // MARK: Pauses

    private func entry(_ seq: Int, _ kind: String, id: String? = nil, _ payload: [String: JSONValue] = [:]) -> GroupEvent {
        GroupEvent(seq: seq, id: id ?? "e\(seq)", kind: kind, actorKind: kind == "message.user" ? "user" : "gateway", actorID: "", payload: .object(payload))
    }

    private func pause(_ seq: Int, of discussion: String, in thread: String) -> GroupEvent {
        entry(seq, "room.activity", ["status": .string("bounded"), "discussion_event_id": .string(discussion), "thread_id": .string(thread)])
    }

    @Test func aPauseCanBeContinuedUntilSomethingMovesItOn() {
        let asked = entry(1, "message.user", id: "q1", ["text": .string("plan it"), "thread_id": .string("t1")])
        let paused = pause(5, of: "q1", in: "t1")
        #expect(GroupPause.open(in: [asked, paused], mostContinues: 5) == [5])
        // A gateway that says no number of continues offers none.
        #expect(GroupPause.open(in: [asked, paused], mostContinues: 0).isEmpty)
        // Continued, it is over; and the pause after the next stretch is the one to continue.
        let continued = entry(6, "room.continued", ["discussion_event_id": .string("q1"), "thread_id": .string("t1"), "grant": .number(1)])
        #expect(GroupPause.open(in: [asked, paused, continued], mostContinues: 5).isEmpty)
        #expect(GroupPause.open(in: [asked, paused, continued, pause(9, of: "q1", in: "t1")], mostContinues: 5) == [9])
        // No more often than Hermes allows.
        #expect(GroupPause.open(in: [asked, paused, continued, pause(9, of: "q1", in: "t1")], mostContinues: 1).isEmpty)
        // A Stop ends it, and so does something new said by the person in its thread.
        #expect(GroupPause.open(in: [asked, paused, entry(6, "room.stop_requested")], mostContinues: 5).isEmpty)
        #expect(GroupPause.open(in: [asked, paused, entry(6, "message.user", id: "q2", ["text": .string("and?"), "thread_id": .string("t1")])], mostContinues: 5).isEmpty)
        // Something said in another thread leaves it open.
        #expect(GroupPause.open(in: [asked, paused, entry(6, "message.user", id: "q2", ["text": .string("else"), "thread_id": .string("t2")])], mostContinues: 5) == [5])
        // A settled stretch is no pause.
        #expect(GroupPause.open(in: [asked, entry(5, "room.activity", ["status": .string("settled"), "discussion_event_id": .string("q1")])], mostContinues: 5).isEmpty)
    }

    @Test func aMessagesFilesAreReadFromItsPayload() {
        let said = entry(3, "message.user", ["text": .string(""), "attachments": .array([
            .object(["attachment_id": .string("att_1"), "kind": .string("image"), "name": .string("a.png"), "mime": .string("image/png"), "size": .number(12)]),
            .object(["kind": .string("file"), "name": .string("no id")]),
        ])])
        #expect(said.files == [GroupFile(id: "att_1", kind: "image", name: "a.png", mime: "image/png", size: 12)])
        #expect(said.files[0].isPicture)
        #expect(GroupFile.kind(forMime: "image/jpeg") == "image")
        #expect(GroupFile.kind(forMime: "application/pdf") == "pdf")
        #expect(GroupFile.kind(forMime: "text/plain") == "file")
    }
}
