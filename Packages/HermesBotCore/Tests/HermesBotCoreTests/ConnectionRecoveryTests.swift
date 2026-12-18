import Foundation
import HermesKit
import PretendGateway
import Testing
@testable import HermesBotCore

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ConnectionRecoveryTests {
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(condition())
    }

    @Test func anOutagePreservesTheRosterCardsAndUnsentWords() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        chat.draft = "Keep this here"
        let load = roster.loadCount
        let cards = roster.spacePanels
        try #require(!cards.isEmpty)
        gateway.process.terminate()
        gateway.process.waitUntilExit()
        try await wait { roster.connectionIssue == .reconnecting }
        try await wait { roster.connectionIssue == .offline }
        #expect(roster.phase == .loaded)
        #expect(roster.spacePanels == cards)
        let replacement = try await Pretend(port: gateway.port, whenBusy: "spaces")
        defer { withExtendedLifetime(replacement) {} }
        roster.cameToFront()
        await roster.retryConnection()
        try await wait { roster.connectionIssue == nil }
        #expect(roster.recoveries == 1)
        #expect(roster.loadCount == load)
        #expect(roster.chat(for: bot) === chat)
        #expect(chat.draft == "Keep this here")
        #expect(!chat.isWorking)
    }

    @Test func returningAfterAnUnreachableLaunchRetries() async throws {
        let gateway = try await Pretend()
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        gateway.process.terminate()
        gateway.process.waitUntilExit()
        await roster.load()
        guard case .failed = roster.phase else { Issue.record("Expected an unreachable gateway"); return }
        let replacement = try await Pretend(port: gateway.port)
        defer { withExtendedLifetime(replacement) {} }
        roster.cameToFront()
        try await wait { roster.phase == .loaded }
        #expect(roster.connectionIssue == nil)
    }

    @Test func macLinkRePreparesReliablyAfterGatewayRestart() async throws {
        let gateway = try await Pretend(whenBusy: "authority")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        #expect(roster.phase == .loaded)
        let firstGeneration = roster.connectionGeneration
        #expect(firstGeneration >= 1)
        await roster.macLink.prepare(roster)
        #expect(roster.macLink.hasScope)

        gateway.process.terminate()
        gateway.process.waitUntilExit()
        try await wait { roster.connectionIssue != nil }

        let replacement = try await Pretend(port: gateway.port, whenBusy: "authority")
        defer { withExtendedLifetime(replacement) {} }
        roster.checkConnection()
        try await wait { roster.connectionGeneration > firstGeneration }
        #expect(roster.phase == .loaded)
        #expect(await roster.webClient?.installIsKnown == true)
        #expect(await roster.webClient?.usesSessionAuthority == true)
        await roster.macLink.prepare(roster)
        #expect(roster.macLink.hasScope)
    }

    @Test func singleTransientUnauthorizedDoesNotLatchTokenRefused() async throws {
        let gateway = try await Pretend()
        let port = gateway.port
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        #expect(roster.phase == .loaded)
        #expect(!roster.tokenRefused)

        // Swap in a refusing gateway (simulating a transient proxy/container 403) and trigger one refresh.
        gateway.process.terminate()
        gateway.process.waitUntilExit()
        await roster.webClient?.disconnect()
        let refusing = try await Pretend(port: port, whenBusy: "password-only")
        #expect(await !roster.refreshBots())
        // One unauthorized failure on an already-loaded session must NOT permanently latch tokenRefused.
        #expect(!roster.tokenRefused)

        // When the healthy gateway returns before a second refusal, reconnect succeeds cleanly.
        refusing.process.terminate()
        refusing.process.waitUntilExit()
        let healthy = try await Pretend(port: port)
        #expect(await roster.refreshBots())
        #expect(!roster.tokenRefused)
        #expect(roster.phase == .loaded)

        // Two consecutive unauthorized failures DO latch tokenRefused so we stop hammering the server.
        healthy.process.terminate()
        healthy.process.waitUntilExit()
        await roster.webClient?.disconnect()
        let stillRefusing = try await Pretend(port: port, whenBusy: "password-only")
        defer { withExtendedLifetime(stillRefusing) {} }
        #expect(await !roster.refreshBots())
        #expect(!roster.tokenRefused)
        #expect(await !roster.refreshBots())
        #expect(roster.tokenRefused)
    }
}
