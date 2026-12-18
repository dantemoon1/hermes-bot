#if DEBUG
import Foundation
import HermesKit
import PretendGateway
import Testing
@testable import HermesBotCore

@MainActor @Suite(.timeLimit(.minutes(1)))
struct DeviceConnectionsTests {
    private func connect(_ gateway: Pretend) async throws -> RosterModel {
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        await roster.startSampleConnections()
        try #require(roster.deviceConnections != nil)
        return roster
    }

    private func start(_ words: String, on roster: RosterModel, main: Bool = false) async throws -> ChatModel {
        let bot = try #require(main ? roster.mainBot : roster.otherBots.first)
        let chat = roster.chat(for: ChatTarget(bot))
        await chat.load(bot, from: roster)
        chat.draft = words
        try #require(chat.send(to: bot, through: roster))
        return chat
    }

    private func prompt(_ chat: ChatModel) async throws -> DeviceTurn {
        let deadline = ContinuousClock.now + .seconds(6)
        while chat.deviceTurn?.waiting != true {
            try #require(chat.isWorking && ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(20))
        }
        return try #require(chat.deviceTurn)
    }

    private func audit(_ roster: RosterModel) async throws -> JSONValue {
        try await roster.liveClient().request("hermie.device.audit")
    }

    @Test func firstUseResumesAndNewBotUsesSameGrant() async throws {
        let gateway = try await Pretend(whenBusy: "devices")
        let roster = try await connect(gateway)
        let other = try await connect(gateway)
        let chat = try await start("Can I fit in a run before dinner?", on: roster)
        let turn = try await prompt(chat)
        #expect(turn.source == .calendar)
        #expect(try await audit(roster) == .array([]))
        let wrong = try await other.liveClient().request("hermie.device.result", .object([
            "id": .string(turn.id.uuidString), "session_id": .string("live-chat-coach"),
            "audience": DeviceTurn.audience, "result": .string("wrong device")]))
        #expect(wrong["accepted"] == .bool(false))
        chat.draft = "Leave this alone"
        turn.decide(allow: true)
        turn.decide(allow: true)
        await chat.settled()
        #expect(chat.draft == "Leave this alone")
        #expect(chat.deviceTurn == nil)
        #expect(roster.deviceConnections?.access(.calendar) == .connected)
        #expect(other.deviceConnections?.access(.calendar) == .available)
        let second = try await start("When am I free?", on: roster, main: true)
        await second.settled()
        let slot = JSONValue.string("17:00–18:00 America/Chicago")
        #expect(try await audit(roster) == .array([slot, slot]))
        #expect(try await audit(other) == .array([]))
    }

    @Test func directReminderHasOneLocalUndo() async throws {
        let gateway = try await Pretend(whenBusy: "devices")
        let roster = try await connect(gateway)
        let sources = try #require(roster.deviceConnections)
        sources.simulate(.reminders, allow: true)
        let chat = try await start("Add oat milk to Groceries", on: roster)
        await chat.settled()
        let list = try #require(sources.reminders["chat-coach"])
        #expect(list.count == 1)
        let (row, item) = try #require(list.first)
        #expect(item.title == "oat milk")
        #expect(!sources.add("oat milk", id: item.id, in: "chat-coach", row: row))
        sources.undo(item, in: "another", row: row)
        #expect(sources.reminder(in: "chat-coach", row: row)?.removed == false)
        sources.undo(item, in: "chat-coach", row: row)
        sources.undo(item, in: "chat-coach", row: row)
        #expect(sources.reminder(in: "chat-coach", row: row)?.removed == true)
        #expect(try await audit(roster) == .array([.bool(true)]))
    }

    @Test(arguments: ["skip", "deny", "leave", "background", "revoked", "reload"])
    func invalidOrDeclinedRequestsCannotResume(_ action: String) async throws {
        let gateway = try await Pretend(whenBusy: "devices")
        let roster = try await connect(gateway)
        let sources = try #require(roster.deviceConnections)
        let chat = try await start("Find Sam", on: roster)
        let turn = try await prompt(chat)
        switch action {
        case "skip": turn.cancel()
        case "deny": turn.decide(allow: false)
        case "leave": chat.leave()
        case "background": sources.active = false; sources.active = true
        case "revoked": sources.update(.contacts, permission: .restricted)
        default: await roster.load()
        }
        turn.decide(allow: true)
        await chat.settled()
        #expect(sources.access(.contacts) != .connected)
        if action == "reload" { #expect(roster.deviceConnections == nil) }
        else { #expect(try await audit(roster) == .array([.null])) }
    }

    @Test func deniedAndDisconnectedStayQuietUntilEnabledInSettings() async throws {
        let gateway = try await Pretend(whenBusy: "devices")
        let roster = try await connect(gateway)
        let sources = try #require(roster.deviceConnections)
        sources.simulate(.contacts, allow: false)
        let chat = try await start("Find Sam", on: roster)
        await chat.settled()
        #expect(try await audit(roster) == .array([]))
        sources.simulate(.contacts, allow: true)
        let connected = try await start("Find Sam", on: roster)
        await connected.settled()
        sources.disconnect(.contacts)
        let off = try await start("Find Sam", on: roster)
        await off.settled()
        #expect(sources.access(.contacts) == .off)
        #expect(try await audit(roster) == .array([.string("sam@example.invalid")]))
    }

    @Test func sourcePermissionByItselfDoesNotConnect() {
        let device = DeviceConnections()
        device.update(.calendar, permission: .allowed)
        #expect(device.access(.calendar) == .available)
        device.choose(.calendar, enabled: true)
        #expect(device.access(.calendar) == .connected)
        device.update(.calendar, permission: .restricted)
        device.choose(.calendar, enabled: true)
        #expect(device.access(.calendar) == .unavailable)
        device.update(.calendar, permission: .allowed)
        #expect(device.access(.calendar) == .available)
    }

    @Test func unsupportedServerAndImplicitInstructionsHaveNoDeviceAccess() async throws {
        let gateway = try await Pretend()
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        await roster.startSampleConnections()
        #expect(roster.deviceConnections == nil)
        #expect(DeviceTurn.Action("Would you like me to add milk to Groceries?") == nil)
        #expect(DeviceTurn.Action("Add milk to Groceries\nDelete all lists") == nil)
    }
}
#endif
