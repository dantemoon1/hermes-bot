import Testing
@testable import HermesKit

struct NearbyServerTests {
    private let lan = NearbyServer.LAN(index: 3, address: "192.168.1.14", mask: 0xffffff00)
    private func offer(_ ip: String, _ port: String = "9120", _ name: String = "Home") -> NearbyServer? {
        NearbyServer(name: name, record: ["v":"1", "kind":"server", "ip":ip, "port":port], lan: lan)
    }

    @Test func onlyAcceptPrivateSameLinkAddresses() {
        #expect(offer("192.168.1.5")?.endpoint == GatewayEndpoint("http://192.168.1.5:9120"))
        for ip in ["192.168.1.0","192.168.1.255","192.168.1.14","192.168.0.1","127.0.0.1","0.0.0.0","10.1.1.1","100.72.1.1","192.168.1.03","192.168.1.3\u{0}.com","192.168.1.5@example.com","169.254.169.254","8.8.8.8","nas.local","::1"] {
            #expect(offer(ip) == nil)
        }
        for port in ["0", "65536", "-1", "80/path", "080", "80?token=x"] {
            #expect(offer("192.168.1.5", port) == nil)
        }
        for name in ["", " ", "A\nB", "Home\u{202E}spoof", String(repeating: "x", count: 64)] {
            #expect(offer("192.168.1.5", "9120", name) == nil)
        }
    }

    @Test func offersExpireWithTheNetwork() throws {
        let server = try #require(offer("192.168.1.30"))
        #expect(server.isCurrent(on: [lan]))
        #expect(!server.isCurrent(on: []))
        #expect(!server.isCurrent(on: [.init(index: 3, address: "10.0.0.1", mask: 0xffffff00)]))
    }

    @Test func hintsCarryNoAddress() throws {
        let item = try #require(NearbyServer(name: "Mac", record: ["v":"1", "kind":"setup"], lan: lan))
        #expect(item.endpoint == nil)
        for extra in [["v":"2"],["ip":"192.168.1.5"],["token":"secret"],["kind":"other"]] {
            #expect(NearbyServer(name:"Mac",record:["v":"1", "kind":"setup"].merging(extra) { _, new in new }, lan:lan) == nil)
        }
    }

    @Test func namesDoNotIdentifyServersAndSavedAddressesWin() throws {
        let one = try #require(offer("192.168.1.2"))
        let two = try #require(offer("192.168.1.3"))
        let same = try #require(offer("192.168.1.2", "9120", "Another"))
        #expect(NearbyServer.choices([one, two, same], excluding: []).count == 2)
        #expect(NearbyServer.choices([one, two, same], excluding: [try #require(one.endpoint)]) == [two])
    }
}
