import Foundation
import Testing
@testable import HermesKit

/// One rule decides what a connection may carry: wherever the token may go, so may Mac
/// access, the wallet and device reads. A home network, Tailscale and this Mac are trusted
/// over plain http, as Hermes itself expects; anything else needs https.
@Suite(.timeLimit(.minutes(1)))
struct ConnectionTrustTests {
    private static let trusted = [
        "https://hermes.example.com",
        "https://203.0.113.9:8446",
        "http://192.168.2.1:9119",
        "http://10.0.0.5:9119",
        "http://100.123.30.19:9119",
        "http://[fd00::2]:9119",
        "http://127.0.0.1:9119",
        "http://localhost:9119",
    ]
    private static let untrusted = [
        "http://203.0.113.9:9119",
        "http://8.8.8.8",
        "http://010.0.0.5:9119",
    ]

    @Test func aConnectionIsTrustedExactlyWhereTheTokenMayGo() async throws {
        for address in Self.trusted {
            let client = GatewayClient(endpoint: try #require(GatewayEndpoint(address)), token: "demo")
            #expect(await client.connectionIsTrusted(), "\(address)")
        }
        for address in Self.untrusted {
            let client = GatewayClient(endpoint: try #require(GatewayEndpoint(address)), token: "demo")
            #expect(await !client.connectionIsTrusted(), "\(address)")
        }
    }

    @Test func macAccessAndDeviceReadsFollowTheSameRule() async throws {
        for address in Self.trusted where !address.contains("127.0.0.1") && !address.contains("localhost") {
            let client = GatewayClient(endpoint: try #require(GatewayEndpoint(address)), token: "demo")
            #expect(await client.macAccessKey() != nil, "\(address)")
            #expect(await client.deviceIdentity()?.trusted == true, "\(address)")
        }
        for address in Self.untrusted {
            let client = GatewayClient(endpoint: try #require(GatewayEndpoint(address)), token: "demo")
            #expect(await client.macAccessKey() == nil, "\(address)")
            #expect(await client.deviceIdentity()?.trusted == false, "\(address)")
        }
    }

    @Test func theMacAccessKeyIsTheSameForTheSameServerAndTokenOnly() async throws {
        func key(_ address: String, _ token: String) async throws -> String? {
            await GatewayClient(endpoint: try #require(GatewayEndpoint(address)), token: token).macAccessKey()
        }
        let home = try await key("http://192.168.2.1:9119", "demo")
        #expect(home != nil)
        #expect(try await key("http://192.168.2.1:9119", "demo") == home)
        #expect(try await key("http://192.168.2.1:9119", "other") != home)
        #expect(try await key("http://100.123.30.19:9119", "demo") != home)
    }

    @Test func macAccessKeyMatchesAcrossLANAndTailscaleForSameInstallID() async throws {
        func key(_ address: String, _ token: String, install: String) async throws -> String? {
            let client = GatewayClient(endpoint: try #require(GatewayEndpoint(address)), token: token)
            await client.setInstallIDForTest(install)
            return await client.macAccessKey()
        }
        let lan = try #require(await key("http://192.168.2.1:9119", "demo", install: "inst-123"))
        let tailscale = try #require(await key("http://100.123.30.19:9119", "demo", install: "inst-123"))
        let otherServer = try #require(await key("http://192.168.2.1:9119", "demo", install: "inst-999"))
        let otherToken = try #require(await key("http://100.123.30.19:9119", "other", install: "inst-123"))
        #expect(lan == tailscale)
        #expect(lan != otherServer)
        #expect(lan != otherToken)
    }
}

private extension GatewayClient {
    func setInstallIDForTest(_ id: String) {
        installID = id
        installIsKnown = true
    }
}
