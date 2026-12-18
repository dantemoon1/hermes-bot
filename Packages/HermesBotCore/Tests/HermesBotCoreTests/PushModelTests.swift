import Foundation
import HermesKit
import Testing
@testable import HermesBotCore
import PretendGateway

/// Turning notifications on and off against the pretend gateway, with a pretend phone and relay.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct PushModelTests {
    final class Kept: PushStoring, @unchecked Sendable {
        var registration: PushRegistration?
        var left: [PushRegistration] = []
        var unfinished: String?
        var update: PluginUpdateNote?
        func keep(unfinished: String?) { self.unfinished = unfinished }
        func keep(update: PluginUpdateNote?) { self.update = update }
        func keep(_ registration: PushRegistration?) { self.registration = registration }
        func keep(left: [PushRegistration]) { self.left = left }
    }

    /// A phone, a relay and the gateway they are tried with.
    @MainActor final class Bench {
        let pretend: Pretend
        let roster: RosterModel
        let store = Kept()
        static let commit = String(repeating: "c0de", count: 10)
        var permission = PushModel.Phone.Permission.notAsked
        var allows = true
        var token: String? = "c0ffee"
        var forgotten = 0
        var relayIsUp = true
        var relayRefuses = false
        /// Holds what is asked of the relay until let go.
        var holdsRegister = false
        var holdsLeave = false
        /// Holds the person's answer to iOS's question until let go.
        var holdsPermission = false
        var relay: [String] = []
        var steps: [PushModel.Step?] = []
        /// The version this app needs: what the pretend gateway installs.
        var version: String? = "0.3.0"
        var clock = Date(timeIntervalSince1970: 1_000_000)
        private(set) var push: PushModel!

        init(_ mode: String = "interrupt", loads: Bool = true) async throws {
            pretend = try await Pretend(whenBusy: mode)
            roster = RosterModel(gateway: (pretend.address, "demo"))
            if loads { await roster.load() }
            push = model()
        }

        func model(of other: RosterModel? = nil) -> PushModel {
            PushModel(
                roster: other ?? roster, store: store,
                phone: .init(
                    permission: { self.permission },
                    askPermission: {
                        while self.holdsPermission { try? await Task.sleep(for: .milliseconds(10)) }
                        if self.permission == .notAsked { self.permission = self.allows ? .allowed : .denied }
                        return self.permission == .allowed
                    },
                    token: {
                        guard let token = self.token else { throw PushRelay.Failure.unreachable }
                        return token
                    },
                    forgetToken: { self.forgotten += 1 }, app: "app.example", isSandbox: true),
                plugin: .init(address: "https://example.com/plugin.git", reference: Self.commit, version: version),
                restartDelays: Array(repeating: .milliseconds(300), count: 12),
                now: { MainActor.assumeIsolated { self.clock } },
                register: {
                    self.steps.append(self.push.step)
                    guard self.relayIsUp else { throw PushRelay.Failure.unreachable }
                    guard !self.relayRefuses else { throw PushRelay.Failure.refused(409) }
                    self.relay.append("+\($0.token)")
                    while self.holdsRegister { try await Task.sleep(for: .milliseconds(10)) }
                },
                leave: {
                    guard self.relayIsUp else { throw PushRelay.Failure.unreachable }
                    self.relay.append("-\($0.token)")
                    while self.holdsLeave { try await Task.sleep(for: .milliseconds(10)) }
                })
        }

        func status() async throws -> [String: Any] {
            let (data, _) = try await URLSession.shared.data(from: URL(string: "http://\(pretend.address)/api/status")!)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        func install() async throws -> String { try #require(try await status()["install_id"] as? String) }
        func installs() async throws -> Int { (try await status()["push_installs"] as? [Any])?.count ?? 0 }
        func restarts() async throws -> Int { try await status()["restarts"] as? Int ?? 0 }

        /// Notifications already on with the gateway's plugin as it is.
        func alreadyOn() async throws {
            permission = .allowed
            let pairing = try #require(try await roster.webClient?.pushPairing())
            store.registration = PushRegistration(pairing: pairing, gateway: try await install(), token: "c0ffee")
            push = model()
        }
    }

    private func soon(_ what: String, _ isSo: () -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(10)
        while !isSo() {
            try #require(Date.now < deadline, "Still waiting: \(what)")
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func asksThenInstallsRestartsAndRegisters() async throws {
        let bench = try await Bench()
        #expect(!bench.push.isOn)
        await bench.push.turnOn()
        // Only asked: nothing is put on the gateway, nor the person's leave taken, before the answer.
        #expect(bench.push.asksToInstall && !bench.push.isOn && !bench.push.isBusy)
        #expect(try await bench.installs() == 0)
        #expect(bench.permission == .notAsked)

        await bench.push.install()
        #expect(bench.push.isOn && !bench.push.isBusy && bench.push.problem == nil && bench.store.unfinished == nil)
        #expect(bench.relay == ["+c0ffee"])
        #expect(bench.store.registration?.gateway == (try await bench.install()))
        #expect(try await bench.installs() == 1)
        #expect(try await bench.restarts() == 1)
        let asked = try #require((try await bench.status()["push_installs"] as? [[String: Any]])?.first)
        #expect(asked["identifier"] as? String == "https://example.com/plugin.git")
        #expect(asked["ref"] as? String == Bench.commit)
        #expect(asked["enable"] as? Bool == true)

        bench.push.turnOff()
        #expect(!bench.push.isOn && bench.store.registration == nil && bench.forgotten == 1)
        try await soon("the relay is told") { bench.relay == ["+c0ffee", "-c0ffee"] && bench.store.left.isEmpty }
    }

    @Test func aGatewayThatHasThePluginIsNotAskedAbout() async throws {
        let bench = try await Bench("push")
        await bench.push.turnOn()
        #expect(bench.push.isOn && !bench.push.asksToInstall)
        #expect(try await bench.installs() == 0)
        #expect(try await bench.restarts() == 0)
    }

    @Test func oneThatTakesItUpByItselfIsNotRestarted() async throws {
        let bench = try await Bench("push-hot")
        await bench.push.install()
        #expect(bench.push.isOn)
        #expect(try await bench.installs() == 1)
        #expect(try await bench.restarts() == 0)
    }

    @Test(arguments: [("push-none", PushModel.Problem.notPossible), ("push-refused", .notInstalled), ("push-lost", .didNotComeBack), ("push-no-relay", .noRelay)])
    func whatGoesWrongOnTheGateway(_ mode: String, _ problem: PushModel.Problem) async throws {
        let bench = try await Bench(mode)
        await bench.push.install()
        #expect(bench.push.problem == problem)
        #expect(!bench.push.isOn && !bench.push.isBusy && bench.store.registration == nil && bench.relay.isEmpty)
    }

    /// What answers for Hermes on the web is often apart from what runs the bots, and does not
    /// stop while that is restarted.
    @Test func aRestartThatFailsIsNotTakenForOne() async throws {
        let bench = try await Bench("push-stuck")
        await bench.push.install()
        #expect(bench.push.problem == .didNotComeBack && !bench.push.isOn && bench.relay.isEmpty)
        // The plugin answers by now, and is still not taken for set up, even in a later run.
        let again = bench.model()
        await again.turnOn()
        #expect(again.asksToInstall && !again.isOn && bench.relay.isEmpty)
    }

    @Test func aRestartStillGoingAtTheEndIsTakenForOne() async throws {
        let bench = try await Bench("push-foreground")
        await bench.push.install()
        #expect(bench.push.isOn && bench.push.problem == nil)
    }

    @Test func aRelayChangedIsLeft() async throws {
        let bench = try await Bench("push")
        await bench.push.turnOn()
        let now = try #require(bench.store.registration)
        bench.store.registration = PushRegistration(
            pairing: PushPairing(relay: URL(string: "https://old.example.com")!, installKey: now.pairing.installKey, previewKey: now.pairing.previewKey)!,
            gateway: now.gateway, token: now.token)
        let again = bench.model()
        await again.connected()
        #expect(bench.store.registration == now)
        try await soon("the old relay is told") { bench.relay == ["+c0ffee", "+c0ffee", "-c0ffee"] && bench.store.left.isEmpty }
    }

    @Test func nothingIsInstalledWithoutLeaveToNotify() async throws {
        let bench = try await Bench()
        bench.allows = false
        await bench.push.install()
        #expect(bench.push.isDenied && !bench.push.isOn && bench.push.problem == nil)
        #expect(try await bench.installs() == 0)
        // Asked again, iOS has already said no.
        await bench.push.turnOn()
        #expect(!bench.push.asksToInstall && !bench.push.isOn)
    }

    @Test func turnedOffInIOSItShowsOffAndComesBack() async throws {
        let bench = try await Bench("push")
        await bench.push.turnOn()
        bench.permission = .denied
        await bench.push.refreshPermission()
        #expect(!bench.push.isOn && bench.store.registration != nil)
        bench.permission = .allowed
        await bench.push.refreshPermission()
        #expect(bench.push.isOn)
    }

    @Test func appleOrTheRelayOutOfReach() async throws {
        let bench = try await Bench("push")
        bench.token = nil
        await bench.push.turnOn()
        #expect(bench.push.problem == .notReached && !bench.push.isOn)
        bench.token = "c0ffee"
        bench.relayIsUp = false
        await bench.push.turnOn()
        #expect(bench.push.problem == .notReached && !bench.push.isOn && bench.store.registration == nil)
        #expect(bench.steps.last == .registering)
        // It may have been heard all the same: told to go, when it can be, unless on again.
        #expect(bench.store.left.map(\.token) == ["c0ffee"])
        bench.relayIsUp = true
        await bench.push.turnOn()
        #expect(bench.push.isOn && bench.push.problem == nil && bench.store.left.isEmpty)
        try await Task.sleep(for: .milliseconds(100))
        #expect(bench.relay == ["+c0ffee"])
    }

    @Test func turnedOffMidwayItStaysOff() async throws {
        let bench = try await Bench()
        let turning = Task { await bench.push.install() }
        try await soon("Hermes is restarting") { bench.push.step == .restarting }
        #expect(bench.push.isOn)
        bench.push.turnOff()
        await turning.value
        #expect(!bench.push.isOn && bench.push.problem == nil && bench.relay.isEmpty && bench.store.registration == nil)
    }

    /// The relay may hear that the phone is gone before it hears that it has come, though it
    /// was told the other way about: so it is told again once it has answered both.
    @Test func turnedOffWhileRegisteringTheRelayIsToldLast() async throws {
        let bench = try await Bench("push")
        bench.holdsRegister = true
        bench.holdsLeave = true
        let turning = Task { await bench.push.turnOn() }
        try await soon("it is registering") { bench.relay == ["+c0ffee"] }
        bench.push.turnOff()
        try await soon("it is leaving") { bench.relay == ["+c0ffee", "-c0ffee"] }
        bench.holdsRegister = false
        await turning.value
        #expect(bench.store.left.map(\.token) == ["c0ffee"])
        bench.holdsLeave = false
        try await soon("the relay is told again") { bench.relay == ["+c0ffee", "-c0ffee", "-c0ffee"] && bench.store.left.isEmpty }
        #expect(!bench.push.isOn && bench.store.registration == nil)
    }

    @Test func aRelayOutOfReachIsToldLater() async throws {
        let bench = try await Bench("push")
        await bench.push.turnOn()
        bench.relayIsUp = false
        bench.push.turnOff()
        try await Task.sleep(for: .milliseconds(100))
        #expect(bench.store.left.map(\.token) == ["c0ffee"] && bench.relay == ["+c0ffee"])
        // The next time the app is opened, though its gateway cannot be reached.
        bench.relayIsUp = true
        let again = bench.model()
        await again.opened()
        try await soon("the relay is told") { bench.relay.last == "-c0ffee" && bench.store.left.isEmpty }
        #expect(!again.isOn)
    }

    @Test func openedAgainItRegistersAgainAsItNowIs() async throws {
        let bench = try await Bench("push")
        await bench.push.turnOn()
        bench.token = "decaf0"
        let again = bench.model()
        #expect(again.isOn)
        await again.connected()
        #expect(again.isOn && bench.store.registration?.token == "decaf0")
        try await soon("the old name goes") { bench.relay == ["+c0ffee", "+decaf0", "-c0ffee"] }
        // What cannot be asked just now changes nothing.
        bench.relayIsUp = false
        bench.token = "facade"
        await again.connected()
        #expect(again.isOn && bench.store.registration?.token == "decaf0")
    }

    /// The Keychain outlives the app's being deleted, and iOS's leave does not.
    @Test(arguments: [true, false]) func putBackOnThePhoneItIsOffUntilAskedAbout(_ isConnected: Bool) async throws {
        let bench = try await Bench("push")
        await bench.push.turnOn()
        bench.permission = .notAsked
        let again = bench.model()
        if isConnected { await again.connected() } else { await again.opened() }
        #expect(!again.isOn && bench.store.registration == nil && bench.permission == .notAsked)
        try await soon("the relay is told") { bench.relay == ["+c0ffee", "-c0ffee"] }
        await again.turnOn()
        #expect(again.isOn && bench.permission == .allowed)
    }

    @Test func aRelayThatWillNotHaveThePhoneSaysSo() async throws {
        let bench = try await Bench("push")
        bench.relayRefuses = true
        await bench.push.turnOn()
        #expect(bench.push.problem == .refused && !bench.push.isOn)
        bench.relayRefuses = false
        await bench.push.turnOn()
        #expect(bench.push.isOn && bench.push.problem == nil)
        // Later, and it is asked again the next time.
        bench.relayRefuses = true
        await bench.push.connected()
        #expect(bench.push.problem == .refused && !bench.push.isOn && bench.store.registration != nil)
        bench.relayRefuses = false
        await bench.push.connected()
        #expect(bench.push.isOn && bench.push.problem == nil)
    }

    @Test func aPluginJustInstalledWithNoRelayIsNotWaitedFor() async throws {
        let bench = try await Bench("push-bare")
        await bench.push.install()
        #expect(bench.push.problem == .noRelay && !bench.push.isOn)
        #expect(try await bench.installs() == 1)
        #expect(try await bench.restarts() == 0)
    }

    @Test func aPluginTakenOffTheGatewayTurnsItOff() async throws {
        let bench = try await Bench()
        bench.permission = .allowed
        bench.store.registration = PushRegistration(
            pairing: PushPairing(relay: URL(string: "https://relay.example.com")!, installKey: String(repeating: "0", count: 64), previewKey: Data(count: 32))!,
            gateway: bench.roster.gatewayAddress!, token: "c0ffee")
        let push = bench.model()
        #expect(push.isOn)
        await push.connected()
        #expect(!push.isOn && bench.store.registration == nil)
    }

    @Test func theGatewayLeftTurnsItOff() async throws {
        let bench = try await Bench("push")
        await bench.push.turnOn()
        bench.push.disconnected()
        #expect(!bench.push.isOn && bench.store.registration == nil)
        try await soon("the relay is told") { bench.relay.last == "-c0ffee" }
        // Left on for another gateway, from an app closed too soon.
        await bench.push.turnOn()
        let kept = try #require(bench.store.registration)
        bench.store.registration = PushRegistration(pairing: kept.pairing, gateway: "elsewhere", token: kept.token)
        let push = bench.model()
        await push.connected()
        #expect(!push.isOn && bench.store.registration == nil)
    }

    /// One gateway is the same by whatever address it is reached, and another at the same one is not.
    @Test func theGatewayIsKnownByItsInstall() async throws {
        let bench = try await Bench("push")
        await bench.push.turnOn()
        let kept = try #require(bench.store.registration)
        #expect(kept.gateway == (try await bench.install()))
        // Turned on before it said which it is: kept, and by that from then on.
        bench.store.registration = PushRegistration(pairing: kept.pairing, gateway: bench.roster.gatewayAddress!, token: kept.token)
        var push = bench.model()
        await push.connected()
        #expect(push.isOn && bench.store.registration == kept)
        #expect(!bench.relay.contains("-c0ffee"))
        // The same one, reached another way.
        let other = RosterModel(gateway: (bench.pretend.address.replacing("127.0.0.1", with: "localhost"), "demo"))
        await other.load()
        try #require(other.phase == .loaded)
        #expect(other.gatewayAddress != bench.roster.gatewayAddress)
        push = bench.model(of: other)
        await push.connected()
        #expect(push.isOn && bench.store.registration == kept)
    }

    /// An older Hermes gives no id, and is known by its address.
    @Test func aGatewayWithNoInstallIsKnownByItsAddress() async throws {
        let bench = try await Bench("no-revisions")
        await bench.push.install()
        #expect(bench.push.isOn && bench.store.registration?.gateway == bench.roster.gatewayAddress)
        await bench.push.connected()
        #expect(bench.push.isOn)
    }

    /// A notification's chat may have many newer than it, or have gone on in another session.
    @Test func aChatTheListDoesNotReachIsFetched() async throws {
        let bench = try await Bench()
        let roster = bench.roster
        _ = await roster.refreshRegularChats()
        for id in ["reg-older", "reg-older-0"] {
            roster.regularState.openedFromSearch = [:]
            roster.regularState.chats.removeAll { $0.id == "reg-older" }
            #expect(try await roster.regularChat(bringingIn: id)?.id == "reg-older")
            #expect(try await roster.regularChat(bringingIn: id)?.title == "Old migration script")
            #expect(roster.regularChats.filter { $0.id == "reg-older" }.count == 1)
        }
        // It stays through the next reading, whether that reaches it or not.
        _ = await roster.refreshRegularChats()
        #expect(roster.regularState.openedFromSearch["reg-older"] != nil)
        for id in ["reg-archived", "reg-hidden", "nowhere"] {
            #expect(try await roster.regularChat(bringingIn: id) == nil)
        }
    }

    @Test func withNoAddressForThePluginThereIsNothingToTurnOn() {
        let commit = Bench.commit, address = "https://example.com/a.git"
        #expect(PushModel.Plugin(address: " ", reference: commit) == nil)
        #expect(PushModel.Plugin(address: nil, reference: commit) == nil)
        #expect(PushModel.Plugin(address: address, reference: commit)?.reference == commit)
        for wrong in ["http://example.com/a.git", "git@example.com:a/b.git", "file:///a", "a/b", "https://", "https://me@example.com/a.git"] {
            #expect(PushModel.Plugin(address: wrong, reference: commit) == nil)
        }
        // Nor without the one commit of it to take.
        for wrong in [nil, "", "main", "v0.1.0", String(commit.dropLast()), commit + "0", commit.uppercased()] {
            #expect(PushModel.Plugin(address: address, reference: wrong) == nil)
        }
    }

    // MARK: Keeping the plugin up to date

    @Test func anOldPluginTakenUpAtOnceIsUpdatedWithNothingAsked() async throws {
        let bench = try await Bench("push-old-hot")
        try await bench.alreadyOn()
        let kept = try #require(bench.store.registration)
        await bench.push.connected()
        #expect(try await bench.installs() == 1)
        #expect(try await bench.restarts() == 0)
        #expect(bench.push.isOn && !bench.push.restartWaits && !bench.push.asksToRestart && bench.push.problem == nil)
        #expect(bench.store.registration?.pairing == kept.pairing)
        let asked = try #require((try await bench.status()["push_installs"] as? [[String: Any]])?.first)
        #expect(asked["ref"] as? String == Bench.commit && asked["force"] as? Bool == true)
        await bench.push.connected()
        #expect(try await bench.installs() == 1)
    }

    @Test func anOldPluginThatNeedsARestartWaitsForThePerson() async throws {
        let bench = try await Bench("push-old")
        try await bench.alreadyOn()
        let kept = try #require(bench.store.registration)
        await bench.push.connected()
        #expect(try await bench.installs() == 1)
        #expect(try await bench.restarts() == 0)
        #expect(bench.push.isOn && bench.push.restartWaits && bench.push.asksToRestart && bench.push.problem == nil)
        // Asked once, and not again for this update, in this run or the next.
        bench.push.noteAsked()
        #expect(!bench.push.asksToRestart && bench.push.restartWaits)
        let again = bench.model()
        #expect(!again.restartWaits)
        await again.connected()
        #expect(again.restartWaits && !again.asksToRestart)
        #expect(try await bench.installs() == 1)
        await again.restartForUpdate()
        #expect(try await bench.restarts() == 1)
        #expect(again.isOn && !again.restartWaits && again.problem == nil)
        // The same keys, so every phone paired goes on being notified.
        #expect(bench.store.registration?.pairing == kept.pairing)
        await again.connected()
        #expect(try await bench.installs() == 1)
        #expect(try await bench.restarts() == 1)
    }

    @Test func aRestartThatDoesNotComeBackLeavesItWaiting() async throws {
        let bench = try await Bench("push-old-lost")
        try await bench.alreadyOn()
        await bench.push.connected()
        #expect(bench.push.restartWaits)
        await bench.push.restartForUpdate()
        #expect(bench.push.problem == .didNotComeBack && bench.push.restartWaits && bench.push.isOn && !bench.push.isBusy)
        // Said in an alert only where it was asked for from one, and not once Settings says it.
        #expect(bench.push.restartFailed == nil)
        await bench.push.restartForUpdate(fromAlert: true)
        #expect(bench.push.restartFailed == .didNotComeBack)
        bench.push.isInSettings = true
        #expect(bench.push.restartFailed == nil)
    }

    /// A restart is done only once the plugin proves the gateway runs what this app needs.
    @Test func aRestartAfterWhichTheGatewayStillRunsTheOldOneIsNotDone() async throws {
        let bench = try await Bench("push-old-unchanged")
        try await bench.alreadyOn()
        await bench.push.connected()
        await bench.push.restartForUpdate(fromAlert: true)
        #expect(try await bench.restarts() == 1)
        #expect(bench.push.problem == .didNotComeBack && bench.push.restartFailed == .didNotComeBack && bench.push.restartWaits)
    }

    /// Two devices with different versions of the app never move the gateway back.
    @Test func aNewerPluginIsLeftAsItIs() async throws {
        let bench = try await Bench("push-newer")
        try await bench.alreadyOn()
        await bench.push.connected()
        bench.push.turnOff()
        await bench.push.turnOn()
        #expect(bench.push.isOn && !bench.push.asksToInstall && !bench.push.restartWaits)
        #expect(try await bench.installs() == 0)
    }

    /// Nor is a newer one turned off or hidden put over by turning notifications on: no route
    /// answers for it, and Hermes's inventory still names it. Nothing is asked, and Hermes is
    /// not restarted, which would not turn it on.
    @Test(arguments: ["push-newer-off", "push-newer-hidden"])
    func turningOnOverANewerCopyOutOfSightPutsNothingOverIt(_ mode: String) async throws {
        let bench = try await Bench(mode)
        await bench.push.turnOn()
        #expect(!bench.push.asksToInstall)
        #expect(try await bench.installs() == 0)
        #expect(try await bench.restarts() == 0)
        #expect(!bench.push.isOn && bench.push.problem == .notPossible)
    }

    /// One put there while the person was being asked is seen just before installing, and not
    /// put over either.
    @Test func aNewerCopyPutThereWhileAskingIsNotPutOver() async throws {
        let bench = try await Bench("push-newer-later")
        await bench.push.turnOn()
        #expect(bench.push.asksToInstall)
        await bench.push.install()
        #expect(try await bench.installs() == 0)
        #expect(try await bench.restarts() == 0)
        #expect(!bench.push.isOn && bench.push.problem == .notPossible)
    }

    /// A look asked for while another is under way (the app coming to the front as it connects)
    /// is made after it, not passed over.
    @Test func aLookAskedForMeanwhileIsMadeAfter() async throws {
        let bench = try await Bench("push")
        try await bench.alreadyOn()
        bench.holdsRegister = true
        let first = Task { await bench.push.connected() }
        try await soon("the first look registers") { bench.relay.count == 1 }
        await bench.push.connected()
        #expect(bench.relay.count == 1)
        bench.holdsRegister = false
        await first.value
        #expect(bench.relay == ["+c0ffee", "+c0ffee"])
    }

    /// Reached at another address of the same install while turning on (LAN ↔ Tailscale), within
    /// one load or after a reload on it: turning on goes on, and is not taken for stopped.
    @Test(arguments: [false, true]) func turningOnGoesOnWhenTheSameGatewayIsReachedAnotherWay(_ reloads: Bool) async throws {
        let bench = try await Bench("push")
        bench.holdsPermission = true
        let turning = Task { await bench.push.turnOn() }
        try await soon("the person is asked") { bench.push.step == .permission }
        let load = bench.roster.loadCount
        if reloads {
            await bench.roster.load()
            #expect(bench.roster.loadCount != load && bench.roster.phase == .loaded)
        } else {
            bench.roster.gatewayAddress = "100.64.0.7:8642"
        }
        bench.holdsPermission = false
        await turning.value
        #expect(bench.push.isOn && bench.push.problem == nil && bench.relay == ["+c0ffee"])
        #expect(bench.push.activityRegistration != nil)
    }

    /// A connection whose own look could not be made (the gateway not answering yet at launch)
    /// is looked at again in full when the app comes to the front, so Live Activities get a
    /// registration in that run after all.
    @Test func aConnectionThatCouldNotLookIsLookedAtAgainOnComingToTheFront() async throws {
        let bench = try await Bench("push")
        try await bench.alreadyOn()
        let later = RosterModel(gateway: (bench.pretend.address, "demo"))
        let push = bench.model(of: later)
        await push.connected()
        #expect(push.activityRegistration == nil && bench.relay.isEmpty)
        await later.load()
        try #require(later.phase == .loaded)
        await push.opened()
        #expect(push.isOn && push.activityRegistration != nil && bench.relay == ["+c0ffee"])
    }

    /// Coming to the front only looks at the update: a route that does not answer just then (as
    /// while Hermes comes back from a restart) turns nothing off, and nothing is registered again.
    @Test func comingToTheFrontTurnsNothingOff() async throws {
        let bench = try await Bench("push")
        try await bench.alreadyOn()
        await bench.push.connected()
        #expect(bench.relay == ["+c0ffee"])
        var request = URLRequest(url: URL(string: "http://\(bench.pretend.address)/api/push-away")!)
        request.httpMethod = "POST"
        _ = try await URLSession.shared.data(for: request)
        await bench.push.opened()
        #expect(bench.push.isOn && bench.relay == ["+c0ffee"])
    }

    /// One from before the plugin's route read the disk is known to be old by Hermes's inventory,
    /// and brought up to date. Its route cannot say what the gateway runs, so Hermes's own answer
    /// to the install decides: here, that its gateway has not taken it up. The restart then waits
    /// for the person and is done on Hermes's word that it restarted.
    @Test func anAncientPluginHermesSaysIsNotTakenUpWaitsForARestart() async throws {
        let bench = try await Bench("push-ancient")
        try await bench.alreadyOn()
        let kept = try #require(bench.store.registration)
        await bench.push.connected()
        #expect(try await bench.installs() == 1)
        #expect(bench.push.isOn && bench.push.restartWaits && bench.push.asksToRestart)
        // Coming to the front keeps it, the update not being due again.
        await bench.push.opened()
        #expect(bench.push.restartWaits)
        #expect(try await bench.installs() == 1)
        await bench.push.restartForUpdate(fromAlert: true)
        #expect(try await bench.restarts() == 1)
        #expect(bench.push.isOn && !bench.push.restartWaits && bench.push.problem == nil && bench.push.restartFailed == nil)
        #expect(bench.store.registration?.pairing == kept.pairing)
        await bench.push.connected()
        #expect(try await bench.installs() == 1)
        #expect(try await bench.restarts() == 1 && !bench.push.restartWaits)
    }

    /// Hermes's answer is this run's alone: the app opened again does not ask, and the update is
    /// taken up at Hermes's next restart, however that comes.
    @Test func whatHermesSaidOfAnInstallIsNotKept() async throws {
        let bench = try await Bench("push-ancient")
        try await bench.alreadyOn()
        await bench.push.connected()
        #expect(bench.push.restartWaits)
        let again = bench.model()
        await again.connected()
        #expect(!again.restartWaits && !again.asksToRestart)
        #expect(try await bench.installs() == 1)
        // Nor does turning off and on again, or a gateway left, keep it.
        bench.push.turnOff()
        #expect(!bench.push.restartWaits)
    }

    /// Where Hermes says it took the install up, nothing waits, whatever the route cannot say.
    @Test func anAncientPluginTakenUpAtOnceOwesNothing() async throws {
        let bench = try await Bench("push-ancient-hot")
        try await bench.alreadyOn()
        await bench.push.connected()
        #expect(try await bench.installs() == 1)
        #expect(bench.push.isOn && !bench.push.restartWaits && !bench.push.asksToRestart)
    }

    /// Nor where Hermes's answer says nothing either way: a restart is offered only on its word.
    @Test func anInstallAnswerThatSaysNothingOwesNothing() async throws {
        let bench = try await Bench("push-ancient-mute")
        try await bench.alreadyOn()
        await bench.push.connected()
        #expect(try await bench.installs() == 1)
        #expect(bench.push.isOn && !bench.push.restartWaits && !bench.push.asksToRestart)
    }

    /// Where the plugin can say what the gateway runs, it alone decides, whatever Hermes answered.
    @Test func wherePluginProvesWhatRunsItDecides() async throws {
        let bench = try await Bench("push-old-live")
        try await bench.alreadyOn()
        await bench.push.connected()
        #expect(try await bench.installs() == 1)
        #expect(bench.push.isOn && !bench.push.restartWaits && !bench.push.asksToRestart)
    }

    /// Where neither the plugin nor Hermes's inventory can say what is on disk, it is left as it is.
    @Test func anUpdateIsNotPutOverWhatCannotBeSeen() async throws {
        let bench = try await Bench("push-ancient-nohub")
        try await bench.alreadyOn()
        await bench.push.connected()
        #expect(try await bench.installs() == 0)
        #expect(bench.push.isOn && !bench.push.restartWaits)
    }

    @Test func aPluginThatNamesNoVersionIsOld() async throws {
        let bench = try await Bench("push-unversioned")
        try await bench.alreadyOn()
        await bench.push.connected()
        #expect(try await bench.installs() == 1)
    }

    /// An app that is not told the version it needs installs where there is none, and never updates.
    @Test func anAppThatDoesNotKnowItsVersionNeverUpdates() async throws {
        let bench = try await Bench("push-old")
        bench.version = nil
        try await bench.alreadyOn()
        await bench.push.connected()
        #expect(try await bench.installs() == 0 && !bench.push.restartWaits)
    }

    @Test func aFailedUpdateIsTriedAgainLaterNotAtOnce() async throws {
        let bench = try await Bench("push-old-refused")
        try await bench.alreadyOn()
        await bench.push.connected()
        #expect(try await bench.installs() == 1)
        #expect(bench.push.isOn && bench.push.problem == nil && !bench.push.restartWaits)
        await bench.push.connected()
        await bench.push.opened()
        await bench.model().connected()
        #expect(try await bench.installs() == 1)
        bench.clock += 7 * 60 * 60
        await bench.push.connected()
        #expect(try await bench.installs() == 2)
    }

    /// Its time come, it is tried when the app comes to the front, as well as when it connects.
    @Test func aDueUpdateIsTriedWhenTheAppComesToTheFront() async throws {
        let bench = try await Bench("push-old-refused")
        try await bench.alreadyOn()
        // Before this run's connection has looked, coming to the front makes that look in full.
        await bench.push.opened()
        #expect(try await bench.installs() == 1)
        // Then not again until it is due.
        await bench.push.opened()
        await bench.push.connected()
        #expect(try await bench.installs() == 1)
        bench.clock += 7 * 60 * 60
        await bench.push.opened()
        #expect(try await bench.installs() == 2)
    }

    /// Where the plugin cannot prove what the gateway runs, Hermes's answer to the install says a
    /// restart is owed, and Hermes's restart status says when it is done. Not put there again.
    @Test func aGatewayThatCannotBeToldGoesByHermesAnswer() async throws {
        let bench = try await Bench("push-old-unproven")
        try await bench.alreadyOn()
        await bench.push.connected()
        #expect(try await bench.installs() == 1)
        #expect(bench.push.restartWaits && bench.push.asksToRestart)
        await bench.push.restartForUpdate()
        #expect(try await bench.restarts() == 1)
        #expect(bench.push.isOn && !bench.push.restartWaits && bench.push.problem == nil)
        bench.clock += 7 * 60 * 60
        await bench.push.connected()
        #expect(try await bench.installs() == 1 && !bench.push.restartWaits)
    }

    /// Hermes reloads its plugins and says so even where this one then failed to load: the plugin
    /// still proves the gateway runs the old one, so a restart is offered.
    @Test func aReloadThatDidNotLoadItWaitsForARestart() async throws {
        let bench = try await Bench("push-old-unloaded")
        try await bench.alreadyOn()
        await bench.push.connected()
        #expect(try await bench.installs() == 1)
        #expect(bench.push.restartWaits && bench.push.asksToRestart)
    }

    /// An install with no answer that did not happen offers no restart, and is tried again later.
    @Test func anUnansweredInstallThatDidNotHappenOffersNoRestart() async throws {
        let bench = try await Bench("push-old-dropped")
        try await bench.alreadyOn()
        await bench.push.connected()
        let tried = try await bench.installs()
        #expect(tried >= 1)
        #expect(bench.push.isOn && !bench.push.restartWaits && !bench.push.asksToRestart)
        await bench.push.connected()
        #expect(try await bench.installs() == tried)
    }

    /// A restart owed is worked out from what the plugin says, whoever put the update there, and
    /// only once this run has read it for the gateway notifications are on for.
    @Test func aRestartOwedIsSeenWhoeverPutTheUpdateThere() async throws {
        let bench = try await Bench("push-old-installed")
        try await bench.alreadyOn()
        let push = bench.model()
        #expect(!push.restartWaits && !push.asksToRestart)
        await push.restartForUpdate()
        #expect(try await bench.restarts() == 0)
        await push.connected()
        #expect(push.restartWaits && push.asksToRestart)
        #expect(try await bench.installs() == 0)
        // Gone with the gateway.
        push.disconnected()
        #expect(!push.restartWaits && !push.asksToRestart)
    }

    /// Settings shows the restart already, so with it open nothing more is asked; and nothing
    /// at all where iOS has notifications off.
    @Test func settingsCountsAsAskedAndADeniedPhoneIsNotAsked() async throws {
        let bench = try await Bench("push-old")
        try await bench.alreadyOn()
        bench.push.isInSettings = true
        await bench.push.connected()
        #expect(bench.push.restartWaits && !bench.push.asksToRestart && bench.store.update?.isAsked == true)

        let later = try await Bench("push-old-installed")
        try await later.alreadyOn()
        await later.push.connected()
        #expect(later.push.asksToRestart)
        later.push.isInSettings = true
        #expect(!later.push.asksToRestart && later.store.update?.isAsked == true)

        let denied = try await Bench("push-old")
        try await denied.alreadyOn()
        denied.permission = .denied
        await denied.push.connected()
        #expect(!denied.push.asksToRestart && !denied.push.restartWaits)
        #expect(try await denied.installs() == 0)
    }

    /// Asked once for one commit of the plugin: an app that needs a later one asks again.
    @Test func askedOnceForEachUpdate() async throws {
        let bench = try await Bench("push-old-installed")
        try await bench.alreadyOn()
        await bench.push.connected()
        bench.push.noteAsked()
        #expect(!bench.push.asksToRestart)
        bench.store.update = PluginUpdateNote(
            gateway: try #require(bench.store.registration?.gateway), reference: String(repeating: "beef", count: 10),
            tried: .distantPast, isAsked: true)
        let again = bench.model()
        await again.connected()
        #expect(again.restartWaits && again.asksToRestart)
    }

    /// A restart made by other means (the host started again, Hermes updated) is seen once the
    /// plugin is read again: nothing is owed then, and nothing restarted.
    @Test func aRestartMadeElsewhereIsSeen() async throws {
        let bench = try await Bench("push-old-installed")
        try await bench.alreadyOn()
        await bench.push.connected()
        #expect(bench.push.restartWaits)
        var request = URLRequest(url: URL(string: "http://\(bench.pretend.address)/api/reboot")!)
        request.httpMethod = "POST"
        _ = try await URLSession.shared.data(for: request)
        // Asked from the alert put up before it: the gateway is looked at again first.
        await bench.push.restartForUpdate(fromAlert: true)
        #expect(!bench.push.restartWaits && !bench.push.asksToRestart)
        #expect(bench.push.restartFailed == nil && bench.push.problem == nil)
        #expect(try await bench.restarts() == 0)
        await bench.push.connected()
        #expect(!bench.push.restartWaits)
        #expect(try await bench.restarts() == 0)
        #expect(try await bench.installs() == 0)
    }

    /// And when the app comes to the front.
    @Test func aRestartMadeElsewhereIsSeenWhenTheAppComesToTheFront() async throws {
        let bench = try await Bench("push-old-installed")
        try await bench.alreadyOn()
        await bench.push.connected()
        #expect(bench.push.restartWaits)
        var request = URLRequest(url: URL(string: "http://\(bench.pretend.address)/api/reboot")!)
        request.httpMethod = "POST"
        _ = try await URLSession.shared.data(for: request)
        await bench.push.opened()
        #expect(!bench.push.restartWaits && !bench.push.asksToRestart)
    }

    /// Turning on where the plugin is old asks, as where there is none, and brings it up to date.
    @Test func turningOnWithAnOldPluginUpdatesIt() async throws {
        let bench = try await Bench("push-old")
        await bench.push.turnOn()
        #expect(bench.push.asksToInstall && !bench.push.isOn)
        #expect(try await bench.installs() == 0)
        await bench.push.install()
        #expect(bench.push.isOn && bench.push.problem == nil && !bench.push.restartWaits)
        #expect(try await bench.installs() == 1)
        #expect(try await bench.restarts() == 1)
    }

    /// And where the update is there and not taken up, it asks the same and restarts.
    @Test func turningOnWithARestartOwedRestarts() async throws {
        let bench = try await Bench("push-old-installed")
        await bench.push.turnOn()
        #expect(bench.push.asksToInstall && !bench.push.isOn)
        await bench.push.install()
        #expect(bench.push.isOn && bench.push.problem == nil && !bench.push.restartWaits)
        #expect(try await bench.installs() == 0)
        #expect(try await bench.restarts() == 1)
    }

    /// If relay registration fails during initial connected(), opened() retries the full
    /// connection check and registers once the relay recovers.
    @Test func aFailedRegistrationOnConnectIsRetriedOnForeground() async throws {
        let bench = try await Bench("push")
        try await bench.alreadyOn()
        bench.relayIsUp = false
        await bench.push.connected()
        #expect(bench.push.activityRegistration == nil)
        #expect(bench.push.needsConnectionCheck)
        #expect(bench.relay.isEmpty)

        bench.relayIsUp = true
        await bench.push.opened()
        #expect(bench.push.activityRegistration != nil)
        #expect(!bench.push.needsConnectionCheck)
        #expect(bench.relay == ["+c0ffee"])
    }

    /// Replacing the gateway in place (incrementing loadCount while staying loaded) immediately
    /// stops exposing the previous gateway's activityRegistration until verified on the new load.
    @Test func switchingGatewayInvalidatesActivityRegistrationImmediately() async throws {
        let bench = try await Bench("push")
        try await bench.alreadyOn()
        await bench.push.connected()
        #expect(bench.push.activityRegistration != nil)
        #expect(!bench.push.needsConnectionCheck)

        // Simulate a reload / gateway switch in place.
        await bench.roster.load()
        #expect(bench.push.activityRegistration == nil)
        #expect(bench.push.needsConnectionCheck)

        await bench.push.connected()
        #expect(bench.push.activityRegistration != nil)
        #expect(!bench.push.needsConnectionCheck)
    }

    /// If the roster switches to another gateway while a relay POST is in flight, the late
    /// registration must never be stamped onto the new load or exposed to Live Activities.
    @Test func aLateRegistrationDuringGatewaySwitchIsNotExposedToLiveActivities() async throws {
        let first = try await Bench("push")
        try await first.alreadyOn()
        first.holdsRegister = true
        let connect = Task { await first.push.connected() }
        while first.relay.isEmpty { try await Task.sleep(for: .milliseconds(10)) }

        // While the relay POST for the first gateway is suspended, switch the roster to a different gateway.
        let second = try await Pretend(whenBusy: "push")
        _ = await first.roster.connect(address: second.address, token: "demo")
        first.holdsRegister = false
        await connect.value

        #expect(first.push.activityRegistration == nil)
        #expect(first.push.needsConnectionCheck)
    }

    /// ensureRegisteredForActivity() awaits an in-flight check and its queued re-registration
    /// instead of returning early before the relay has accepted the device.
    @Test func ensureRegisteredForActivityAwaitsInFlightRegistration() async throws {
        let bench = try await Bench("push")
        try await bench.alreadyOn()
        bench.holdsRegister = true
        let first = Task { await bench.push.connected() }
        while bench.relay.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        var secondResult: PushRegistration?
        let second = Task {
            secondResult = await bench.push.ensureRegisteredForActivity()
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(secondResult == nil)
        bench.holdsRegister = false
        await first.value
        await second.value
        #expect(secondResult != nil)
        #expect(bench.relay.count == 2)
    }

    @Test func versionsAreComparedPartByPart() {
        #expect(PluginVersion("0.10.0")! > PluginVersion("0.9.9")!)
        #expect(PluginVersion("1")! == PluginVersion("1.0.0")!)
        #expect(PluginVersion("0.2.0-dev")! == PluginVersion("0.2.0")!)
        #expect(PluginVersion("0.2.0.7")! == PluginVersion("0.2.0")!)
        for none in [nil, "", "v1", "dev", ".1"] { #expect(PluginVersion(none) == nil) }
    }
}
