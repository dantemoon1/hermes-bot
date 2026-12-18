import HermesBotCore
import AppIntents
import Foundation
import Testing
@testable import Hermes_Bot

@MainActor
struct ControlTests {
    private let bot = ShareRecipient(id: "private-profile", name: "Trips", faces: [.main])
    private let team = ShareRecipient(id: "group:remote-room", name: "Book club", faces: [])

    @Test func controlsHaveOpaqueIDsAndFollowOnlyTheOriginalConversation() throws {
        let scope = UUID()
        let token = UUID()
        let list = ShareDirectory(scope: scope, recipients: [bot, team], picturePending: false, conversations: [bot.id: token])
        let person = try #require(list.control(for: bot))
        let group = try #require(list.control(for: team))
        #expect(list.resolveControl(person.id) == bot)
        #expect(list.resolveControl(group.id) == team)
        #expect(list.resolveControl("") == nil)
        #expect(list.resolveControl(bot.id) == nil)
        let json = String(decoding: try JSONEncoder().encode([person, group]), as: UTF8.self)
        #expect(!json.contains(bot.id) && !json.contains("remote-room") && !json.contains(scope.uuidString))

        let renamed = ShareRecipient(id: bot.id, name: "Flights", faces: [])
        let changed = ShareDirectory(scope: scope, recipients: [renamed], picturePending: true, conversations: list.conversations)
        #expect(changed.resolveControl(person.id) == renamed)
        #expect(changed.resolveControl(group.id) == nil)
        let replaced = ShareDirectory(scope: UUID(), recipients: [bot, team], picturePending: false, conversations: [bot.id: UUID()])
        #expect(replaced.resolveControl(person.id) == nil)
        #expect(replaced.resolveControl(group.id) == nil)
    }

    @Test func aGroupControlWaitsForTheFirstListButDoesNotRearmRecording() throws {
        let scope = UUID()
        let initial = ShareDirectory(scope: scope, recipients: [bot], picturePending: false)
        let loaded = ShareDirectory(scope: scope, recipients: [bot, team], picturePending: false)
        let token = try #require(loaded.control(for: team)?.id)
        let start = ContinuousClock.now
        let pending = ShareBridge.Request(destination: .control(token), record: true, created: start)
        #expect(initial.resolveControl(token) == nil)
        #expect(pending.waitingForGroup(in: initial, awaitingList: true))
        #expect(!pending.waitingForGroup(in: initial, awaitingList: false))
        let shortcut = ShareBridge.Request(destination: .shortcut(scope.uuidString + ":" + team.id), record: false)
        #expect(shortcut.waitingForGroup(in: initial, awaitingList: true))
        #expect(!shortcut.waitingForGroup(in: loaded, awaitingList: false))
        #expect(loaded.resolveControl(token) == team)
        let owner = RosterModel(readsEnvironment: false)
        let voice = VoiceShortcut()
        voice.request(team.id, in: owner, now: pending.created)
        #expect(!voice.take(team.id, in: owner, now: start + .seconds(15)))
    }

    @Test func aDisconnectedControlExpiresWithoutJumpingToAnotherChat() throws {
        let bridge = ShareBridge()
        let owner = RosterModel(readsEnvironment: false)
        bridge.requestControl("group:pending", record: true)
        let pending = try #require(bridge.request)
        bridge.openShortcut(on: owner, now: pending.created + .seconds(16))
        #expect(bridge.request == pending)
        bridge.openShortcut(on: owner, now: pending.created + .seconds(25))
        #expect(bridge.request == nil)
        #expect(!bridge.unavailable)
    }

    @Test func theControlCarriesOnlyItsConfiguredActionAndRecipient() throws {
        let recipient = ControlDestination(id: UUID().uuidString, name: "Garden", group: false)
        let open = UseHermieControl(recipient, record: false)
        let talk = UseHermieControl(recipient, record: true)
        #expect(open.token == recipient.id && !open.record)
        #expect(talk.token == recipient.id && talk.record)
        #expect(UseHermieControl(nil, record: true).token.isEmpty)
    }

    @Test func replacingAControlCancelsAnEarlierRecordingRequest() {
        let bridge = ShareBridge()
        let owner = RosterModel(readsEnvironment: false)
        let voice = VoiceShortcut.shared
        voice.request(bot.id, in: owner)
        bridge.requestControl("new", record: false)
        #expect(!voice.take(bot.id, in: owner))
        #expect(bridge.request?.destination == .control("new"))
        #expect(bridge.request?.record == false)
        bridge.cancelShortcut()
        #expect(bridge.request == nil)
    }

    #if DEBUG
    @Test func onlyAManualRecordingCanEarnTheGuide() {
        let voice = VoiceRecorder()
        voice.fixture = true
        voice.begin(held: false, fromShortcut: true)
        #expect(voice.fromShortcut)
        voice.discard()
        voice.begin(held: true)
        #expect(!voice.fromShortcut)
        voice.discard()
    }
    #endif
}
