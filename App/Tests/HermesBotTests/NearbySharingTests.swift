import dnssd
import Foundation
import HermesKit
import Network
import Testing
@testable import HermesBot

@MainActor
struct NearbySharingTests {
    @Test func noGatewaySecretsInPublication() throws {
        let ip = "192.168.1.30"
        let txt = NearbyAnnouncement.record(ip: ip, port: 9120)
        #expect(txt.dictionary == ["v":"1", "kind":"server", "ip":ip, "port":"9120"])
        #expect(NearbyAnnouncement.record(ip: ip, port: nil).dictionary == ["v":"1", "kind":"setup"])
        for invalid in ["https://192.168.1.30", "http://localhost:9120", "https://remote.example", "http://192.168.1.30/webapp", "http://user@192.168.1.30"] {
            #expect(NearbySharing.ownAddress(invalid) == nil)
        }
    }

    /// Local-only DNS-SD never announces the fixture on a real network.
    @Test func localRegistrationEndsWithThePopover() async throws {
        let instance = NearbyAnnouncement()
        let events = instance.register(network: UInt32.max, ip: "192.168.1.30", port: 9120)
        defer { instance.stop() }
        let timer = Task {
            try await Task.sleep(for: .seconds(5))
            instance.stop()
        }
        defer { timer.cancel() }
        var values = events.makeAsyncIterator()
        #expect(await values.next() == true)
        instance.stop()
        #expect(await values.next() == nil)
    }
}
