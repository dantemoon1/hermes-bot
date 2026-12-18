import AppIntents
import Foundation
import Testing
@testable import Hermes_Bot

struct CatchUpWidgetTests {
    @MainActor @Test func favoriteOpensInTheAppAndSupersedesPendingCatchUpWithoutRecording() async throws {
        let bridge = ShareBridge.shared
        let phone = PhoneNotifications.shared
        defer {
            bridge.cancelShortcut()
            phone.catchUpRequested = nil
        }
        phone.catchUpRequested = .now
        let bot = ControlDestination(id: UUID().uuidString, name: "Garden", group: false)
        #expect(UseHermieControl.allowedExecutionTargets == .main)
        _ = try await UseHermieControl(bot, record: false).perform()
        #expect(bridge.request?.destination == .control(bot.id))
        #expect(bridge.request?.record == false)
        #expect(phone.catchUpRequested == nil)
    }

    @Test func withoutALeadThePayloadStillContainsOnlyCountsAndExpiry() throws {
        let counts = CatchUpCounts(decisions: 1, updates: 3, working: 2)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let data = try JSONEncoder().encode(CatchUpCounts.Snapshot(counts, now: now))
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(fields.keys) == ["counts", "expires"])
        let body = try #require(fields["counts"] as? [String: Int])
        #expect(body == ["decisions": 1, "updates": 3, "working": 2])
        #expect(CatchUpCounts.Snapshot.current(data, now: now)?.counts == counts)
        #expect(CatchUpCounts.Snapshot.current(data, now: now.addingTimeInterval(CatchUpCounts.lifetime)) == nil)
        #expect(CatchUpCounts.Snapshot.current(data, now: now.addingTimeInterval(-60)) == nil)
        #expect(CatchUpCounts.Snapshot.current(Data(), now: now) == nil)
    }

    @Test func countCopySkipsEmptySectionsAndAgreesWithTheNumber() {
        #expect(CatchUpCounts(decisions: 0, updates: 0, working: 0).lines == ["All caught up"])
        #expect(CatchUpCounts(decisions: 1, updates: 0, working: 1).lines == ["1 needs you", "1 in progress"])
        #expect(CatchUpCounts(decisions: 2, updates: 1, working: 0).lines == ["2 need you", "1 update"])
        #expect(CatchUpCounts(decisions: 0, updates: 3, working: 0).lines == ["3 updates"])
    }

    @Test func favoritesFollowTheChosenOrderAndNeverSubstituteAnotherAccountOrGroup() {
        let first = ControlDestination(id: UUID().uuidString, name: "Garden", group: false)
        let second = ControlDestination(id: UUID().uuidString, name: "Trips", group: false)
        let group = ControlDestination(id: UUID().uuidString, name: "Garden", group: true)
        let replacement = ControlDestination(id: UUID().uuidString, name: "Garden", group: false)
        let ordered = [second.id, first.id, group.id, first.id]
        #expect(FavoriteBot.resolve(ordered, in: [first, second, group]) == [second, first])
        #expect(FavoriteBot.resolve(ordered, in: [replacement, group]).isEmpty)
        let renamed = ControlDestination(id: second.id, name: "Flights", group: false)
        #expect(FavoriteBot.resolve(ordered, in: [renamed]) == [renamed])
        #expect(FavoriteBot.resolve([], in: [first]).isEmpty)
    }
}
