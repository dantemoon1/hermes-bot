import Foundation
import HermesKit
import PretendGateway
import Testing
@testable import HermesBotCore

@MainActor
struct ReachabilityTests {
    @Test func aFailedCheckNeverDisconnectsTheChat() async throws {
        let gateway = try await Pretend(whenBusy: "teamwork")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        #expect(await roster.checkReachability() == nil)
        await roster.load()
        let connection = try #require(roster.connectionID)
        let bots = roster.bots.map(\.id)
        #expect(await roster.checkReachability() == .answered(cellular: false))
        for state in ["down", "up"] {
            let url = try #require(URL(string: "http://" + gateway.address + "/api/status-" + state))
            _ = try await URLSession.shared.data(from: url)
            let result = await roster.checkReachability()
            #expect(result == (state == "down" ? .unavailable : .answered(cellular: false)))
            #expect(roster.connectionID == connection)
            #expect(roster.bots.map(\.id) == bots)
        }
    }
}
