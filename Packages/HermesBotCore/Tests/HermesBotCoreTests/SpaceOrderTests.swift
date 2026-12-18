import Foundation
import HermesKit
import PretendGateway
import Testing
@testable import HermesBotCore

@MainActor
struct SpaceOrderTests {
    private func open(_ gateway: Pretend) async -> RosterModel {
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        roster.isLookedAt = false
        await roster.load()
        return roster
    }

    @Test func crossBotMovesUseFinalIndicesAndOnlyWriteOpaqueOrderOnMain() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let roster = await open(gateway)
        let load = roster.loadCount
        let before = roster.spacePanels
        try #require(before.count == 3)
        let main = try #require(roster.mainBot)
        #expect(await roster.moveSpace(before[1], to: 0, in: load - 1) == false)
        #expect(await roster.moveSpace(before[1], to: -1, in: load) == false)
        #expect(await roster.moveSpace(before[1], to: before.count, in: load) == false)
        #expect(await roster.moveSpace(before[1], to: 1, in: load))
        #expect(roster.mainBot?.uiMeta["hermes-bot"]?["spaceOrder"] == nil)
        #expect(await roster.moveSpace(before[2], to: 0, in: load))
        #expect(roster.spacePanels == [before[2], before[0], before[1]])
        #expect(await roster.moveSpace(before[0], to: 2, in: load))
        let other = await open(gateway)
        #expect(other.spacePanels == [before[2], before[1], before[0]])
        #expect(other.mainBot?.uiMeta["hermes-bot"]?["read"] == main.uiMeta["hermes-bot"]?["read"])
        for owner in other.bots {
            #expect(owner.spacePanels == before.filter { $0.botID == owner.id })
            if !owner.isDefault { #expect(owner.uiMeta["hermes-bot"]?["spaceOrder"] == nil) }
        }
        let order = try #require(other.mainBot?.uiMeta["hermes-bot"]?["spaceOrder"])
        let hashes = try order.decode([String].self)
        #expect(Set(hashes).count == before.count)
        #expect(hashes.allSatisfy { Data(base64Encoded: $0)?.count == 15 })
        for panel in before {
            #expect(!hashes.contains { $0.contains(panel.path) || $0.contains(panel.title) })
        }
    }

    @Test func refusalLeavesOrderAloneAndRevisionRetryPreservesUnrelatedChanges() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let roster = await open(gateway)
        let before = roster.spacePanels
        try #require(before.count == 3)
        let api = try #require(URL(string: "http://\(gateway.address)/api/"))
        _ = try await URLSession.shared.data(from: api.appendingPathComponent("refuse-next-meta"))
        #expect(await roster.moveSpace(before[0], to: 2, in: roster.loadCount) == false)
        #expect(roster.spacePanels == before)
        #expect(!roster.canMoveSpaces)
        #expect(await roster.moveSpace(before[0], to: 2, in: roster.loadCount) == false)
        let fresh = await open(gateway)
        #expect(fresh.canMoveSpaces)
        _ = try await URLSession.shared.data(from: api.appendingPathComponent("overtake"))
        #expect(await fresh.moveSpace(before[0], to: 2, in: fresh.loadCount))
        let other = await open(gateway)
        #expect(other.spacePanels == [before[1], before[2], before[0]])
        #expect(other.mainBot?.uiMeta["hermes-bot"]?["elsewhere"] == .number(1))
    }

    @Test func unseenAdditionsLeadAndOtherDevicesMovesSurvive() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let roster = await open(gateway)
        let other = await open(gateway)
        let before = roster.spacePanels
        try #require(before.count == 3)
        let fresh = try #require(SpacePanel(botID: "books", path: "/demo/forecast.html", title: "Fresh"))
        #expect(await other.moveSpace(before[1], to: 0, in: other.loadCount))
        #expect(await other.keepPanel(fresh, adding: true, in: other.loadCount))
        #expect(other.spacePanels == [fresh, before[1], before[0], before[2]])
        // This device still sees the original list. Only move the last card
        // before its neighbor, keeping the other device's move and addition.
        #expect(await roster.moveSpace(before[2], to: 1, in: roster.loadCount))
        let expected = [fresh, before[2], before[1], before[0]]
        #expect(roster.spacePanels == expected)
        let again = await open(gateway)
        #expect(again.spacePanels == expected)
    }

    @Test func removedCardsStayGoneAndResavingTheSameFileDoesNotInheritItsPosition() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let roster = await open(gateway)
        let before = roster.spacePanels
        try #require(before.count == 3)
        let old = before[1]
        #expect(await roster.moveSpace(old, to: 2, in: roster.loadCount))
        let other = await open(gateway)
        #expect(await other.keepPanel(old, adding: false, in: other.loadCount))
        #expect(other.spacePanels == [before[0], before[2]])
        let newer = try #require(SpacePanel(botID: old.botID, path: old.path, title: old.title,
                                            saved: old.saved.addingTimeInterval(1)))
        #expect(await other.keepPanel(newer, adding: true, in: other.loadCount))
        #expect(other.spacePanels == [newer, before[0], before[2]])
        #expect(await roster.moveSpace(old, to: 0, in: roster.loadCount) == false)
        #expect(roster.spacePanels == other.spacePanels)
        #expect(await other.keepPanel(before[2], adding: false, in: other.loadCount))
        #expect(await roster.moveSpace(newer, to: 2, in: roster.loadCount))
        let again = await open(gateway)
        #expect(again.spacePanels == [before[0], newer])
    }
}
