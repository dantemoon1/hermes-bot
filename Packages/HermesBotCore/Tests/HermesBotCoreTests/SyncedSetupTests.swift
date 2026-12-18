#if os(macOS)
import Foundation
import HermesKit
import PretendGateway
import Testing
@testable import HermesBotCore

/// A gateway kept in iCloud Keychain, stood in for by one in memory: a device taking one up,
/// putting one there, and being let back in by it.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct SyncedSetupTests {
    /// One of the person's devices: its own store, and the iCloud it shares with the others.
    private struct Device {
        let store: GatewayStore
        let name: String
        let synced: SyncedGatewayStore

        init(_ items: SyncedItemsInMemory) {
            name = "HermesBotTests.\(UUID().uuidString)"
            store = GatewayStore(suite: name, service: name)
            synced = SyncedGatewayStore(items, takesLoopback: true)
        }

        @MainActor func roster() -> RosterModel { RosterModel(store: store, readsEnvironment: false, synced: synced) }

        func cleanUp() {
            try? store.clear()
            UserDefaults().removePersistentDomain(forName: name)
        }
    }

    /// Kept by the keeper in a task of its own, a moment after.
    private func soon(_ what: () -> Bool) async throws {
        for _ in 0..<100 where !what() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(what())
    }

    private func found(at pretend: Pretend) async throws -> GatewayProbe.Found {
        guard case .found(let found) = await GatewayProbe.look(at: pretend.address) else { throw CocoaError(.fileNoSuchFile) }
        return found
    }

    @Test func aSecondDeviceOpensOnTheBotsOfTheFirst() async throws {
        let pretend = try await Pretend()
        let items = SyncedItemsInMemory()
        let mac = Device(items), phone = Device(items)
        defer { mac.cleanUp(); phone.cleanUp() }
        let first = mac.roster()
        // Nothing is there yet: it goes on to setup.
        #expect(first.setupCoversWindow)
        #expect(first.phase == .loading)
        await first.load()
        #expect(first.phase == .needsSetup)
        #expect(await first.connect(address: pretend.address, token: "demo") == nil)
        first.nameGateway("Home")
        try await soon { mac.synced.all().first?.name == "Home" }
        #expect(first.isSynced)

        let second = phone.roster()
        await second.load()
        #expect(second.phase == .loaded)
        #expect(!second.bots.isEmpty)
        #expect(second.gatewayName == "Home")
        #expect(phone.store.read() == .gateway(SavedGateway(address: "http://\(pretend.address)", token: "demo")))
    }

    @Test func aSecondDeviceSignsInForItselfWithThePassword() async throws {
        let pretend = try await Pretend(whenBusy: "password-only")
        let items = SyncedItemsInMemory()
        let mac = Device(items), phone = Device(items)
        defer { mac.cleanUp(); phone.cleanUp() }
        let first = mac.roster()
        #expect(await first.signIn(to: try await found(at: pretend), username: "tester", password: "hunter2") == nil)
        let second = phone.roster()
        await second.load()
        #expect(second.phase == .loaded)
        guard case .signedIn(let one) = mac.store.read(), case .signedIn(let other) = phone.store.read() else {
            Issue.record("Not signed in")
            return
        }
        // Each its own: a refresh token works once.
        #expect(one.refreshToken != other.refreshToken)
        for kind in SyncedItemKind.allCases {
            for data in items.all(kind).values {
                let text = String(decoding: data, as: UTF8.self)
                #expect(!text.contains(one.refreshToken) && !text.contains(other.refreshToken))
            }
        }
        // The password is in iCloud alone.
        #expect(!UserDefaults(suiteName: phone.name)!.dictionaryRepresentation().values.contains { "\($0)".contains("hunter2") })
    }

    @Test func disconnectingIsForThisDeviceAloneUntilTheServerIsPickedAgain() async throws {
        let pretend = try await Pretend()
        let items = SyncedItemsInMemory()
        let mac = Device(items)
        defer { mac.cleanUp() }
        let roster = mac.roster()
        #expect(await roster.connect(address: pretend.address, token: "demo") == nil)
        await roster.signOut()
        #expect(mac.store.read() == .nothing)
        #expect(mac.synced.all().first?.secret == "demo")
        // Offered, and not taken: now, or when the app is next opened.
        await roster.lookForSynced()
        #expect(roster.setupOffers.first?.detail == "Saved in iCloud")
        #expect(roster.syncedToTake() == nil)
        let later = mac.roster()
        #expect(later.phase == .needsSetup)
        await later.load()
        #expect(later.phase == .needsSetup)
        await later.lookForSynced()
        #expect(later.syncedToTake() == nil)
        // Picked, it is this device's again.
        #expect(await later.connect(toSynced: try #require(later.syncedOffers.first?.gateway)) == .connected)
        #expect(!mac.store.leftSynced)
        // Another device was never told of any of it.
        let phone = Device(items)
        defer { phone.cleanUp() }
        let second = phone.roster()
        await second.load()
        #expect(second.phase == .loaded)
    }

    @Test func aServerOutOfReachIsTheFirstRowAndTheNextThatAnswersIsTaken() async throws {
        let pretend = try await Pretend()
        let phone = Device(SyncedItemsInMemory())
        defer { phone.cleanUp() }
        try phone.synced.keep(SyncedGateway(address: "http://127.0.0.1:9", name: "Home", way: .token, usedAt: Date(), secret: "t"))
        let roster = phone.roster()
        await roster.load()
        #expect(roster.phase == .needsSetup)
        #expect(roster.setupOffers.first?.label == "Home")
        #expect(roster.setupOffers.first?.detail == "Can't be reached from here")
        // One set up a minute ago on another device arrives while setup is on screen.
        try phone.synced.keep(SyncedGateway(address: "http://\(pretend.address)", way: .token, usedAt: Date(timeIntervalSince1970: 1), secret: "demo"))
        await roster.lookForSynced()
        #expect(roster.setupOffers.map(\.label) == ["Home", pretend.address])
        #expect(await roster.connect(toSynced: try #require(roster.syncedToTake())) == .connected)

        // A device opened now goes past the one out of reach to the one that answers.
        let pad = Device(SyncedItemsInMemory())
        defer { pad.cleanUp() }
        for gateway in phone.synced.all() { try pad.synced.keep(gateway) }
        let other = pad.roster()
        await other.load()
        #expect(other.phase == .loaded)
        #expect(other.gatewayAddress == pretend.address)
    }

    /// Signed in to before passwords were kept: the address and the username go up once, and
    /// the next device is asked for the password alone.
    @Test func aGatewaySavedBeforeGoesUpOnceAndAsksOnlyForWhatItLacks() async throws {
        let pretend = try await Pretend(whenBusy: "password-only")
        let items = SyncedItemsInMemory()
        let mac = Device(items), phone = Device(items)
        defer { mac.cleanUp(); phone.cleanUp() }
        // As an earlier version left it.
        #expect(await RosterModel(store: mac.store, readsEnvironment: false).signIn(to: try await found(at: pretend), username: "tester", password: "hunter2") == nil)
        let first = mac.roster()
        await first.load()
        #expect(first.phase == .loaded)
        try await soon { !mac.synced.all().isEmpty }
        #expect(mac.synced.all().first?.way == .password(username: "tester"))
        #expect(mac.synced.all().first?.secret == nil)

        let second = phone.roster()
        await second.load()
        #expect(second.phase == .needsSetup)
        let asked = try #require(second.signInAsked)
        #expect(asked.username == "tester" && !asked.again)
        #expect(second.setupOffers.first?.detail == "Sign in required")
        #expect(await second.signIn(to: asked.found, username: asked.username ?? "", password: "hunter2") == nil)
        #expect(mac.synced.all().first?.secret == "hunter2")

        // Taken out of iCloud, it is not put back by a device that had put it there.
        await second.removeSynced(try #require(mac.synced.all().first))
        let again = mac.roster()
        await again.load()
        #expect(again.phase == .loaded)
        again.nameGateway("Home")
        try await Task.sleep(for: .milliseconds(200))
        #expect(mac.synced.all().isEmpty)
    }

    @Test func aTokenAnotherDeviceHasAlreadyGivenIsNotReplacedByAnOldOne() async throws {
        let mac = Device(SyncedItemsInMemory())
        defer { mac.cleanUp() }
        let address = "http://nas.example:9119"
        try mac.store.save(SavedGateway(address: address, token: "old"))
        try mac.synced.keep(SyncedGateway(address: address, name: "Home", way: .token, secret: "newer"))
        let keeper = SavedGatewayKeeper(store: mac.store, synced: mac.synced)
        await keeper.shareSaved()
        #expect(mac.synced.all().first?.secret == "newer")
        #expect(mac.synced.all().first?.name == "Home")
        #expect(mac.store.sharedAddress == address)
    }

    @Test func aSignInThatHasEndedIsMadeAgainWithThePassword() async throws {
        let pretend = try await Pretend(whenBusy: "password-only")
        let mac = Device(SyncedItemsInMemory())
        defer { mac.cleanUp() }
        let address = "http://\(pretend.address)"
        try mac.store.save(SavedSignIn(address: address, provider: "basic", username: "tester", refreshToken: "long-gone"))
        try mac.synced.keep(SyncedGateway(address: address, way: .password(username: "tester"), secret: "hunter2"))
        let roster = mac.roster()
        await roster.load()
        #expect(roster.phase == .loaded)
        #expect(roster.isSignedIn)
        guard case .signedIn(let saved) = mac.store.read() else {
            Issue.record("Not signed in")
            return
        }
        #expect(saved.refreshToken != "long-gone")
    }

    /// The same while the app runs: what is on screen stays, and the next reading works.
    @Test func aSignInThatEndsWhileTheAppRunsIsMadeAgainWhereItStands() async throws {
        let pretend = try await Pretend(whenBusy: "password-only")
        let mac = Device(SyncedItemsInMemory())
        defer { mac.cleanUp() }
        let roster = mac.roster()
        #expect(await roster.signIn(to: try await found(at: pretend), username: "tester", password: "hunter2") == nil)
        let load = roster.loadCount
        let other = try #require(roster.bots.last)
        roster.selectedID = other.id
        // Every session it has given ends, and the connection with them.
        _ = try await URLSession.shared.data(from: URL(string: "http://\(pretend.address)/api/end-sessions")!)
        for _ in 0..<50 where await roster.webClient?.isConnected == true { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await roster.refreshBots())
        #expect(roster.phase == .loaded)
        #expect(roster.loadCount == load)
        #expect(roster.selectedID == other.id)
    }

    @Test func aPasswordRefusedIsTriedOnceAndAskedForAgain() async throws {
        let pretend = try await Pretend(whenBusy: "password-only")
        let mac = Device(SyncedItemsInMemory())
        defer { mac.cleanUp() }
        let address = "http://\(pretend.address)"
        try mac.store.save(SavedSignIn(address: address, provider: "basic", username: "tester", refreshToken: "long-gone"))
        try mac.synced.keep(SyncedGateway(address: address, way: .password(username: "tester"), secret: "changed-since"))
        let roster = mac.roster()
        await roster.load()
        #expect(roster.signInHasEnded)
        #expect(await !roster.letBackIn())
        await roster.signInAgain()
        let asked = try #require(roster.signInAsked)
        #expect(asked.again && asked.username == "tester")
        #expect(roster.showsSetup)
        // Backed out of, the gateway is as it was.
        roster.cancelSignInAgain()
        #expect(!roster.showsSetup && roster.signInHasEnded)
        await roster.signInAgain()
        #expect(await roster.signIn(to: asked.found, username: asked.username ?? "", password: "hunter2") == nil)
        #expect(roster.phase == .loaded && !roster.showsSetup)
        #expect(mac.synced.all().first?.secret == "hunter2")
    }

    /// Sign In… with the gateway out of reach leaves what went wrong on screen, in Chats too.
    @Test func signingInAgainOutOfReachSaysSo() async throws {
        let pretend = try await Pretend(whenBusy: "password-only")
        let mac = Device(SyncedItemsInMemory())
        defer { mac.cleanUp() }
        try mac.store.save(SavedSignIn(address: "http://\(pretend.address)", provider: "basic", username: "tester", refreshToken: "long-gone"))
        let roster = mac.roster()
        await roster.load()
        #expect(roster.signInHasEnded && roster.isToSignInAgain)
        pretend.process.terminate()
        pretend.process.waitUntilExit()
        await roster.signInAgain()
        #expect(roster.signInAsked == nil && !roster.signInHasEnded)
        #expect(roster.isToSignInAgain)
    }

    /// A token changed on another device is taken up here, for the gateway it opens and no other.
    @Test func aTokenChangedElsewhereIsTakenUpHereForThatGatewayAlone() async throws {
        let pretend = try await Pretend()
        let mac = Device(SyncedItemsInMemory())
        defer { mac.cleanUp() }
        let address = "http://\(pretend.address)"
        try mac.store.save(SavedGateway(address: address, token: "old"))
        try mac.synced.keep(SyncedGateway(address: "http://other.example:9119", way: .token, secret: "demo"))
        let roster = mac.roster()
        await roster.load()
        #expect(roster.phase == .failed("The gateway refused the token."))
        try mac.synced.keep(SyncedGateway(address: address, way: .token, secret: "demo"))
        // Come back to with the failure showing, it goes on by itself.
        roster.cameToFront()
        try await soon { roster.phase == .loaded }
        #expect(mac.store.read() == .gateway(SavedGateway(address: address, token: "demo")))
    }

    @Test func aSyncedSecretNoLongerTakenIsAskedForAgain() async throws {
        let pretend = try await Pretend()
        let phone = Device(SyncedItemsInMemory())
        defer { phone.cleanUp() }
        try phone.synced.keep(SyncedGateway(address: "http://\(pretend.address)", name: "Home", way: .token, secret: "old"))
        let roster = phone.roster()
        await roster.load()
        #expect(roster.phase == .needsSetup)
        #expect(roster.setupOffers.first?.detail == "Token wasn't accepted")
        #expect(roster.syncedToTake() == nil)
        guard case .asks(_, let username, let notice) = await roster.connect(toSynced: try #require(roster.syncedOffers.first?.gateway)) else {
            Issue.record("Not asked")
            return
        }
        #expect(username == nil)
        #expect(notice == "The saved token for Home no longer works.")
        #expect(phone.store.read() == .nothing)
    }

    /// A server that has since stopped taking tokens is signed in to the way it now takes.
    @Test func aServerThatNoLongerTakesTokensAsksForAPassword() async throws {
        let pretend = try await Pretend(whenBusy: "password-only")
        let phone = Device(SyncedItemsInMemory())
        defer { phone.cleanUp() }
        let gateway = SyncedGateway(address: "http://\(pretend.address)", name: "Home", way: .token, secret: "old")
        try phone.synced.keep(gateway)
        guard case .asks(_, let username, let notice) = await phone.roster().connect(toSynced: gateway) else {
            Issue.record("Not asked")
            return
        }
        #expect(username == "")
        #expect(notice == "The saved token for Home no longer works.")
    }

    /// On another network the address may be someone else's Hermes: it is sent nothing.
    @Test func anotherHermesAtTheSameAddressIsNotTakenForIt() async throws {
        let pretend = try await Pretend()
        let items = SyncedItemsInMemory()
        let mac = Device(items), phone = Device(items)
        defer { mac.cleanUp(); phone.cleanUp() }
        #expect(await mac.roster().connect(address: pretend.address, token: "demo") == nil)
        try await soon { mac.synced.all().first?.installID != nil }
        var gateway = try #require(mac.synced.all().first)
        #expect(await phone.roster().connect(toSynced: gateway) == .connected)
        gateway.installID = "0123456789abcdef0123456789abcdef"
        gateway.name = "Home"
        try mac.synced.keep(gateway)
        let pad = Device(items)
        defer { pad.cleanUp() }
        let roster = pad.roster()
        await roster.load()
        #expect(roster.phase == .needsSetup)
        #expect(roster.setupOffers.first?.detail == "Can't be reached from here")
        // Nor the Mac's own, let back in with what iCloud holds.
        try pad.store.save(SavedGateway(address: gateway.address, token: "old"))
        await roster.load()
        #expect(roster.phase == .failed("The gateway refused the token."))
    }

    /// A disconnect while one is being taken up is the last word.
    @Test func aDisconnectStopsOneBeingTakenUp() async throws {
        let pretend = try await Pretend()
        let phone = Device(SyncedItemsInMemory())
        defer { phone.cleanUp() }
        try phone.synced.keep(SyncedGateway(address: "http://\(pretend.address)", way: .token, secret: "demo"))
        for wait in [0, 5, 20, 60] {
            phone.store.setLeftSynced(false)
            let roster = phone.roster()
            let taking = Task { await roster.load() }
            try await Task.sleep(for: .milliseconds(wait))
            await roster.signOut()
            await taking.value
            #expect(roster.phase == .needsSetup)
            #expect(phone.store.read() == .nothing)
            #expect(phone.store.leftSynced)
            #expect(roster.syncedToTake() == nil)
        }
    }

    /// Also one that comes just as the taking up begins, before what that starts has run. The
    /// main actor is not let go of between the two, so nothing else can come first.
    @available(macOS 26, *)
    @Test(arguments: ["demo", nil]) func aDisconnectAsOneBeginsToBeTakenUpStopsItToo(secret: String?) async throws {
        let pretend = try await Pretend(whenBusy: secret == nil ? "password-only" : "interrupt")
        let phone = Device(SyncedItemsInMemory())
        defer { phone.cleanUp() }
        try phone.synced.keep(SyncedGateway(address: "http://\(pretend.address)", way: secret == nil ? .password(username: "tester") : .token, secret: secret))
        let roster = phone.roster()
        let taking = Task.immediate { await roster.load() }
        await roster.signOut()
        await taking.value
        #expect(roster.phase == .needsSetup)
        #expect(phone.store.read() == .nothing)
        #expect(phone.store.leftSynced)
        // Nor does setup open on the password of the server just left.
        #expect(roster.signInAsked == nil)
    }

    /// A save that reaches the keeper after the disconnect's clearing is not made.
    @Test func whatWasTakenUpIsNotSavedAfterADisconnect() async throws {
        let phone = Device(SyncedItemsInMemory())
        defer { phone.cleanUp() }
        let gateway = SyncedGateway(address: "http://nas.example:9119", way: .token, secret: "demo")
        try phone.synced.keep(gateway)
        let keeper = SavedGatewayKeeper(store: phone.store, synced: phone.synced)
        let began = await keeper.toTake(gateway.address).generation
        try await keeper.clear()
        await #expect(throws: SavedGatewayKeeper.CalledOff.disconnected) {
            try await keeper.save(SavedGateway(address: gateway.address, token: "demo"), taking: began)
        }
        await #expect(throws: SavedGatewayKeeper.CalledOff.disconnected) {
            try await keeper.save(SavedSignIn(address: gateway.address, provider: "basic", username: "tester", refreshToken: "r"), password: "p", taking: began)
        }
        #expect(phone.store.read() == .nothing)
    }

    /// One removed as it is being connected to is not connected to. The removal comes after
    /// iCloud has been read for what opens it, and before any of it has been sent.
    @available(macOS 26, *)
    @Test(arguments: [false, true]) func aServerRemovedAsItIsTakenUpIsNotConnectedTo(withPassword: Bool) async throws {
        let pretend = try await Pretend(whenBusy: withPassword ? "password-only" : "interrupt")
        let phone = Device(SyncedItemsInMemory())
        defer { phone.cleanUp() }
        let gateway = SyncedGateway(
            address: "http://\(pretend.address)", name: "Home", way: withPassword ? .password(username: "tester") : .token,
            secret: withPassword ? "hunter2" : "demo")
        try phone.synced.keep(gateway)
        let roster = phone.roster()
        let taking = Task.immediate { await roster.connect(toSynced: gateway) }
        await roster.removeSynced(gateway)
        #expect(await taking.value == .failed("Couldn't connect to Home. It's no longer in iCloud."))
        #expect(phone.store.read() == .nothing)
        #expect(phone.synced.all().isEmpty)
        #expect(roster.bots.isEmpty)
    }

    /// Taken out of iCloud on another device as it is picked here, it is not put back.
    @Test func aServerTakenOutMeanwhileIsNotPutBack() async throws {
        let pretend = try await Pretend()
        let phone = Device(SyncedItemsInMemory())
        defer { phone.cleanUp() }
        let gateway = SyncedGateway(address: "http://\(pretend.address)", name: "Home", way: .token, secret: "demo")
        #expect(await phone.roster().connect(toSynced: gateway) == .failed("Couldn't connect to Home. It's no longer in iCloud."))
        // Nor is what opens it, by a device that came in with it a moment before.
        let keeper = SavedGatewayKeeper(store: phone.store, synced: phone.synced)
        try phone.synced.keep(gateway)
        _ = try await keeper.save(SavedGateway(address: gateway.address, token: "demo"), taking: 0)
        try await keeper.removeSynced(gateway.address)
        await keeper.shareSaved()
        #expect(phone.synced.all().isEmpty)
    }

    /// One already refused is not sent again, however often the row is picked.
    @Test func aSecretRefusedIsNotSentAgain() async throws {
        let pretend = try await Pretend()
        let phone = Device(SyncedItemsInMemory())
        defer { phone.cleanUp() }
        let gateway = SyncedGateway(address: "http://\(pretend.address)", way: .token, secret: "demo")
        try phone.synced.keep(gateway)
        let roster = phone.roster()
        roster.refusedSecrets[gateway.address] = "demo"
        guard case .asks = await roster.connect(toSynced: gateway) else {
            Issue.record("Not asked")
            return
        }
        #expect(phone.store.read() == .nothing)
    }

    /// Where nothing syncs, everything is as it was.
    @Test func withNoSyncingNothingIsOfferedOrKept() async throws {
        let pretend = try await Pretend()
        let name = "HermesBotTests.\(UUID().uuidString)"
        let store = GatewayStore(suite: name, service: name)
        defer {
            try? store.clear()
            UserDefaults().removePersistentDomain(forName: name)
        }
        let roster = RosterModel(store: store, readsEnvironment: false)
        #expect(roster.phase == .needsSetup)
        #expect(await roster.connect(address: pretend.address, token: "demo") == nil)
        #expect(!roster.isSynced)
        #expect(store.sharedAddress == nil)
        // Nor for a gateway given outright, though syncing is there.
        let synced = SyncedGatewayStore(SyncedItemsInMemory(), takesLoopback: true)
        let fixed = RosterModel(gateway: (pretend.address, "demo"), store: store, synced: synced)
        await fixed.load()
        #expect(fixed.phase == .loaded)
        #expect(synced.all().isEmpty && !fixed.isSynced)
    }

    /// Two saved addresses for the same Hermes are one row, which uses the one that works.
    @Test func oneServerSavedAtTwoAddressesIsOneRow() async throws {
        let pretend = try await Pretend()
        let items = SyncedItemsInMemory()
        let mac = Device(items)
        defer { mac.cleanUp() }
        #expect(await mac.roster().connect(address: pretend.address, token: "demo") == nil)
        try await soon { mac.synced.all().first?.installID != nil }
        let first = try #require(mac.synced.all().first)
        let port = try #require(URL(string: first.address)?.port)
        // The same server by another name, saved more recently and not signed in to yet.
        try mac.synced.keep(SyncedGateway(address: "http://localhost:\(port)", name: "Home", way: .token,
                                          installID: first.installID, usedAt: Date().addingTimeInterval(60)))
        // Another Hermes altogether, out of reach: a row of its own.
        try mac.synced.keep(SyncedGateway(address: "http://127.0.0.1:9", name: "Cabin", way: .token,
                                          installID: "0123456789abcdef0123456789abcdef", secret: "t"))
        let pad = Device(items)
        defer { pad.cleanUp() }
        let roster = pad.roster()
        await roster.lookForSynced()
        let rows = roster.setupOffers.compactMap(\.synced)
        #expect(rows.count == 2)
        let home = try #require(rows.first { $0.installID == first.installID })
        #expect(home.address == first.address)
        let row = try #require(roster.syncedOffers.first { $0.gateway.installID == first.installID })
        #expect(row.state == .ready)
        // One id whichever address the row uses, and every address it stands for.
        #expect(row.id == "install-\(try #require(first.installID))")
        #expect(Set(row.addresses) == [first.address, "http://localhost:\(port)"])
        // An address saved when plain http to the internet was allowed never stands for the row.
        try pad.synced.keep(SyncedGateway(address: "http://203.0.113.9:9119", name: "Away", way: .token,
                                          installID: first.installID, usedAt: Date().addingTimeInterval(120), secret: "t"))
        await roster.lookForSynced()
        let again = try #require(roster.syncedOffers.first { $0.gateway.installID == first.installID })
        #expect(again.state == .ready)
        #expect(again.gateway.address != "http://203.0.113.9:9119")
        #expect(again.addresses.contains("http://203.0.113.9:9119"))
        // Removing the row removes the server, by every address it was saved under.
        await roster.removeSynced(home)
        #expect(pad.synced.all().map(\.address) == ["http://127.0.0.1:9"])
        #expect(roster.setupOffers.compactMap(\.synced).map(\.address) == ["http://127.0.0.1:9"])
    }

    /// A row stands for its server: when the address it shows fails, another it was saved under is tried.
    @Test func aRowThatFailsTriesTheServersOtherAddress() async throws {
        let pretend = try await Pretend()
        let items = SyncedItemsInMemory()
        let mac = Device(items)
        defer { mac.cleanUp() }
        #expect(await mac.roster().connect(address: pretend.address, token: "demo") == nil)
        try await soon { mac.synced.all().first?.installID != nil }
        let first = try #require(mac.synced.all().first)
        let port = try #require(URL(string: first.address)?.port)
        try mac.synced.keep(SyncedGateway(address: "http://localhost:\(port)", name: "Home", way: .token,
                                          installID: first.installID, usedAt: Date().addingTimeInterval(-60), secret: "demo"))
        let pad = Device(items)
        defer { pad.cleanUp() }
        let roster = pad.roster()
        await roster.lookForSynced()
        let row = try #require(roster.syncedOffers.first)
        #expect(row.gateway.address == first.address)
        // Gone by the time it is chosen, as when the address it shows stops working.
        try pad.synced.remove(first.address)
        #expect(await roster.connect(toSynced: row.gateway) == .connected)
    }

    /// Plain http out onto the internet is never sent a token, and there is no way to allow it.
    @Test func aPublicAddressWithoutHttpsIsRefusedBeforeAnythingIsSent() async throws {
        let device = Device(SyncedItemsInMemory())
        defer { device.cleanUp() }
        let roster = device.roster()
        let failure = await roster.connect(address: "http://203.0.113.9:9119", token: "demo")
        #expect(failure?.text == "This server isn't set up for a secure connection, so nothing was sent. Set up Tailscale or HTTPS on it.")
        #expect(device.synced.all().isEmpty)
        // A home network and Tailscale are fine over plain http, as Hermes expects.
        #expect(await GatewayProbe.mayCarryToken(to: try #require(GatewayEndpoint("http://192.168.1.20:9119"))))
        #expect(await GatewayProbe.mayCarryToken(to: try #require(GatewayEndpoint("http://100.123.30.19:9119"))))
    }

    /// Leaving home Wi-Fi or switching networks fails over to another synced address for the same installID
    /// on both cold launch and live reconnect, preserving the gateway's nickname and synced status.
    @Test func dualAddressFailoverSwitchesToReachableAddressForSameInstallID() async throws {
        let pretend = try await Pretend()
        let items = SyncedItemsInMemory()
        let mac = Device(items)
        defer { mac.cleanUp() }
        let macRoster = mac.roster()
        #expect(await macRoster.connect(address: pretend.address, token: "demo") == nil)
        try await soon { mac.synced.all().first?.installID != nil }
        let live = try #require(mac.synced.all().first)
        let installID = try #require(live.installID)
        let port = try #require(URL(string: live.address)?.port)
        let altAddress = "http://localhost:\(port)"
        try mac.synced.keep(SyncedGateway(address: altAddress, name: "Home", way: .token,
                                          installID: installID, usedAt: Date(), secret: "demo"))

        // 1. Cold launch failover: phone's saved address is unreachable (dead LAN), alternate has same installID.
        let phone = Device(items)
        defer { phone.cleanUp() }
        let deadLAN = "http://127.0.0.1:9"
        try phone.store.save(SavedGateway(address: deadLAN, token: "demo"))
        phone.store.setNickname("Home", standing: .own)
        phone.store.setSharedAddress(deadLAN)
        try phone.synced.keep(SyncedGateway(address: deadLAN, name: "Home", way: .token,
                                            installID: installID, usedAt: Date(), secret: "demo"))
        let phoneRoster = phone.roster()
        await phoneRoster.load()
        #expect(phoneRoster.phase == .loaded)
        #expect(phone.store.address == live.address || phone.store.address == altAddress)
        #expect(phoneRoster.gatewayNickname == "Home")
        #expect(phoneRoster.isSynced)

        // 2. Live reconnect failover: current saved address goes unreachable mid-session, alternate answers.
        let loadBefore = phoneRoster.loadCount
        let working = try #require(phone.store.address)
        try phone.store.save(SavedGateway(address: deadLAN, token: "demo"))
        phone.store.setNickname("Home", standing: .own)
        phone.store.setSharedAddress(deadLAN)
        await phoneRoster.webClient?.disconnect()
        #expect(await phoneRoster.refreshBots())
        #expect(phoneRoster.phase == .loaded)
        #expect(phoneRoster.loadCount == loadBefore)
        #expect(phone.store.address == working || phone.store.address == altAddress || phone.store.address == live.address)
        #expect(phone.store.address != deadLAN)
        #expect(phoneRoster.isSynced)
    }

    /// Signed-in failover with an expired refresh token across two reachable addresses must terminate
    /// cleanly on the sign-in-ended screen instead of recursively bouncing between both addresses.
    @Test func signedInFailoverWithExpiredRefreshTokenTerminatesCleanly() async throws {
        let pretend = try await Pretend(whenBusy: "password-only")
        let items = SyncedItemsInMemory()
        let device = Device(items)
        defer { device.cleanUp() }
        let port = pretend.port
        let primary = "http://127.0.0.1:\(port)"
        let alternate = "http://localhost:\(port)"
        guard case .found(let found) = await GatewayProbe.look(atExactly: try #require(GatewayEndpoint(primary))),
              let installID = found.installID else {
            Issue.record("Expected Pretend installID")
            return
        }
        // Two reachable synced addresses for the same installID, with no stored password and an expired refresh token.
        try device.synced.keep(SyncedGateway(address: primary, name: "Home", way: .password(username: "tester"),
                                             installID: installID, usedAt: Date()))
        try device.synced.keep(SyncedGateway(address: alternate, name: "Home", way: .password(username: "tester"),
                                             installID: installID, usedAt: Date()))
        try device.store.save(SavedSignIn(address: primary, provider: "basic", username: "tester", refreshToken: "expired-token"))
        device.store.setSharedAddress(primary)

        let roster = device.roster()
        await roster.load()
        #expect(roster.signInHasEnded)
    }
}
#endif
