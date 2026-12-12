import Foundation
import Testing
@testable import HermesKit

struct SyncedGatewayTests {
    @Test func aGatewayComesBackAsItWasKeptWithTheLastUsedFirst() throws {
        let store = SyncedGatewayStore(SyncedItemsInMemory())
        let old = SyncedGateway(address: "http://nas.local:9119", name: "Home", plainHTTPChosen: true, way: .token, usedAt: Date(timeIntervalSince1970: 1), secret: "t0ken")
        let new = SyncedGateway(address: "https://hermes.example.com", way: .password(username: "sam"), usedAt: Date(timeIntervalSince1970: 2), secret: "p4ss")
        try store.keep(old)
        try store.keep(new)
        #expect(store.all() == [new, old])
        #expect(old.label == "Home")
        #expect(new.label == "hermes.example.com")
        #expect(!"\(store.all())".contains("p4ss"))
        try store.remove(old.address)
        #expect(store.all() == [new])
    }

    /// Naming the gateway on one device while its password changes on another keeps both.
    @Test func whatOpensAGatewayIsNotPutBackByAChangeToItsDetails() throws {
        let items = SyncedItemsInMemory()
        let store = SyncedGatewayStore(items)
        var gateway = SyncedGateway(address: "https://hermes.example.com", way: .password(username: "sam"), secret: "old")
        try store.keep(gateway)
        let secret = items.all(.secret)
        gateway.name = "Home"
        gateway.secret = nil
        try store.keep(gateway)
        #expect(items.all(.secret) == secret)
        #expect(store.all().first?.secret == "old")
        #expect(store.all().first?.name == "Home")
    }

    /// Two items arrive in either order, and the secret says which way in it is for: a token
    /// is never taken for a password, nor one person's password for another's.
    @Test func aSecretIsUsedForTheWayInItWasGivenFor() throws {
        let store = SyncedGatewayStore(SyncedItemsInMemory())
        let address = "https://hermes.example.com"
        try store.keep(SyncedGateway(address: address, way: .token, secret: "t0ken"))
        try store.keep(SyncedGateway(address: address, way: .password(username: "sam")))
        #expect(store.all().first?.way == .token)
        #expect(store.all().first?.secret == "t0ken")
        try store.keep(SyncedGateway(address: address, way: .password(username: "sam"), secret: "p4ss"))
        #expect(store.all().first?.way == .password(username: "sam"))
        // Named, by a device that has not heard yet.
        try store.keep(SyncedGateway(address: address, name: "Home", way: .token))
        #expect(store.all().first?.way == .password(username: "sam"))
        #expect(store.all().first?.secret == "p4ss")
    }

    @Test func oneOnlyItsOwnComputerCanReachIsNeverKept() throws {
        let items = SyncedItemsInMemory()
        let store = SyncedGatewayStore(items)
        for address in ["http://127.0.0.1:9119", "http://localhost:9119", "http://[::1]:9119", "http://localhost.:9119", "http://0.0.0.0:9119",
                        "http://[0:0:0:0:0:0:0:1]:9119", "http://[::ffff:127.0.0.1]:9119"] {
            try store.keep(SyncedGateway(address: address, way: .token, secret: "t"))
        }
        #expect(SyncedItemKind.allCases.allSatisfy { items.all($0).isEmpty })
    }

    /// Whatever else is there under our name, the rest is still offered.
    @Test func anItemThatCannotBeReadIsPassedOver() throws {
        let items = SyncedItemsInMemory()
        let store = SyncedGatewayStore(items)
        items.write(Data("nonsense".utf8), as: "https://a.example.com", .details)
        try store.keep(SyncedGateway(address: "https://b.example.com", way: .token, secret: "t"))
        items.write(Data("nonsense".utf8), as: "https://b.example.com", .secret)
        #expect(store.all().map(\.address) == ["https://b.example.com"])
        #expect(store.all().first?.secret == nil)
    }

    /// A copy run by hand has no Keychain group, so nothing syncs and nothing is asked.
    @Test func withNoGroupThereIsNoSyncing() {
        #expect(SyncedKeychain(group: nil) == nil)
        #expect(SyncedKeychain(group: "") == nil)
        #if os(macOS)
        #expect(SyncedKeychain(group: "XXXXXXXXXX.com.example.not-ours") == nil)
        #endif
        #expect(SyncedGatewayStore.forApp() == nil)
    }
}
