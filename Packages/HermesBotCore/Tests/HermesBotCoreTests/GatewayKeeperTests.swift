import Foundation
import HermesKit
import Testing
@testable import HermesBotCore

/// Atomic undo of a this-Mac save, including what else has been saved since.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct GatewayKeeperTests {
    private func store() -> (GatewayStore, cleanUp: () -> Void) {
        let name = "HermesBotTests.\(UUID().uuidString)"
        let store = GatewayStore(suite: name, service: name)
        return (store, {
            try? store.clear()
            UserDefaults().removePersistentDomain(forName: name)
        })
    }

    @Test func undoingThisMacPutsBackTheGatewayAndItsNickname() async throws {
        let (store, cleanUp) = store()
        defer { cleanUp() }
        let gateway = SavedGateway(address: "http://nas.example:9119", token: "saved-token")
        try store.save(gateway, plainHTTPChosen: true)
        store.setNickname("Home NAS")
        let keeper = SavedGatewayKeeper(store: store)

        let saved = try await keeper.saveThisMac()
        #expect(store.read() == .thisMac)
        #expect(await keeper.undoThisMac(saved))
        #expect(store.read() == .gateway(gateway))
        #expect(store.plainHTTPChosen)
        #expect(store.nickname == "Home NAS")
    }


    @Test func undoingAnEarlierThisMacSaveDoesNotReplaceALaterOne() async throws {
        let (store, cleanUp) = store()
        defer { cleanUp() }
        let keeper = SavedGatewayKeeper(store: store)
        let first = try await keeper.saveThisMac()
        _ = try await keeper.saveThisMac()

        #expect(await !keeper.undoThisMac(first))
        #expect(store.read() == .thisMac)
    }

    @Test func undoingThisMacAfterAClearLeavesNothingCleared() async throws {
        let (store, cleanUp) = store()
        defer { cleanUp() }
        let keeper = SavedGatewayKeeper(store: store)
        let saved = try await keeper.saveThisMac()

        try await keeper.clear()
        #expect(await !keeper.undoThisMac(saved))
        #expect(store.read() == .nothing)
    }

    @Test func undoingThisMacDoesNotReplaceAGatewaySavedSince() async throws {
        let (store, cleanUp) = store()
        defer { cleanUp() }
        let first = SavedGateway(address: "http://first.example:9119", token: "first-token")
        let other = SavedGateway(address: "http://other.example:9119", token: "other-token")
        try store.save(first)
        let keeper = SavedGatewayKeeper(store: store)
        let saved = try await keeper.saveThisMac()

        _ = try await keeper.save(other, plainHTTPChosen: false)
        #expect(await !keeper.undoThisMac(saved))
        #expect(store.read() == .gateway(other))
    }

    @Test func undoingThisMacDoesNotReplaceAClearSince() async throws {
        let (store, cleanUp) = store()
        defer { cleanUp() }
        let first = SavedGateway(address: "http://first.example:9119", token: "first-token")
        try store.save(first)
        let keeper = SavedGatewayKeeper(store: store)
        let saved = try await keeper.saveThisMac()

        try await keeper.clear()
        #expect(await !keeper.undoThisMac(saved))
        #expect(store.read() == .nothing)
    }
}
