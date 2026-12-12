import Foundation
import HermesBotUI
import HermesKit
import Testing
@testable import HermesBotCore
import PretendGateway

/// A bot's face chosen in its details while earlier saves of it are still on their way, as
/// the Mac's pane and the iPhone's screen both keep it (`ChoiceSaves`), against the pretend
/// gateway. Saves of one bot's notes go one at a time, so they are answered in the order made.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct FaceSaveTests {
    private let red = AvatarLook(shape: .heart, color: .red)
    private let blue = AvatarLook(shape: .star, color: .blue)

    private func open(_ pretend: Pretend) async throws -> (RosterModel, Bot) {
        let roster = RosterModel(gateway: (pretend.address, "demo"))
        await roster.load()
        return (roster, try #require(roster.bots.first { $0.id != "default" }))
    }

    private func refuseNextSave(_ pretend: Pretend) async throws {
        _ = try await URLSession.shared.data(from: URL(string: "http://\(pretend.address)/api/refuse-next-meta")!)
    }

    /// Red, then blue, then red again, with the first red refused: that refusal is not the
    /// latest choice, so it puts nothing back, and the face ends as the gateway keeps it.
    /// (Compared by value, as the Mac's pane once did, the first refusal took itself for the
    /// second red and put back the face from before all three, which then stuck.)
    @Test func anEarlierRefusalOfTheSameFaceChosenAgainPutsNothingBack() async throws {
        let pretend = try await Pretend()
        let (roster, bot) = try await open(pretend)
        let before = roster.look(for: bot)
        try #require(before != red && before != blue)
        var saves = ChoiceSaves(before)

        let first = saves.choose(red)!
        let second = saves.choose(blue)!
        let third = saves.choose(red)!
        #expect(saves.saving == 3)

        try await refuseNextSave(pretend)
        let refused = await roster.update(bot, look: red)
        #expect(refused != nil)
        do { let shown = saves.settle(first, kept: refused == nil, held: roster.look(for: bot)); #expect(shown == nil) }
        let blueSaved = await roster.update(bot, look: blue)
        do { let shown = saves.settle(second, kept: blueSaved == nil, held: roster.look(for: bot)); #expect(shown == nil) }
        let redSaved = await roster.update(bot, look: red)
        #expect(redSaved == nil)
        do { let shown = saves.settle(third, kept: redSaved == nil, held: roster.look(for: bot)); #expect(shown == red) }
        #expect(roster.look(for: bot) == red)
        #expect(saves.saving == 0)
    }

    /// The latest choice refused shows what the gateway holds, an earlier choice that landed
    /// meanwhile included, never the face from before both.
    @Test func aRefusalOfTheLatestShowsWhatTheGatewayHolds() async throws {
        let pretend = try await Pretend()
        let (roster, bot) = try await open(pretend)
        let before = roster.look(for: bot)
        var saves = ChoiceSaves(before)

        let first = saves.choose(red)!
        let second = saves.choose(blue)!
        let redSaved = await roster.update(bot, look: red)
        do { let shown = saves.settle(first, kept: redSaved == nil, held: roster.look(for: bot)); #expect(shown == nil) }
        try await refuseNextSave(pretend)
        let refused = await roster.update(bot, look: blue)
        #expect(refused != nil)
        do { let shown = saves.settle(second, kept: refused == nil, held: roster.look(for: bot)); #expect(shown == red) }
        #expect(saves.asked == red)
        // Showing it again is no new choice to save.
        do { let shown = saves.choose(red); #expect(shown == nil) }
    }

    /// A face changed elsewhere is taken up only while the screen shows the old one and has
    /// nothing of its own on the way.
    @Test func aChangeFromElsewhereWaitsForTheScreensOwnSaves() {
        var saves = ChoiceSaves(red)
        do { let shown = saves.heard(red, blue, shown: red); #expect(shown == blue) }
        let mine = saves.choose(red)
        #expect(mine != nil)
        do { let shown = saves.heard(blue, .main, shown: red); #expect(shown == nil) }
        do { let shown = saves.settle(mine!, kept: true, held: red); #expect(shown == red) }
        do { let shown = saves.heard(red, .main, shown: blue); #expect(shown == nil) }
    }
}
