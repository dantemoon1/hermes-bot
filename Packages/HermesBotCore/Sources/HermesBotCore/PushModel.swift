import Foundation
import HermesKit
import Observation

/// Notifications on this phone, as Settings turns them on and off: the gateway's plugin, the
/// relay, and what the phone keeps of both.
@MainActor @Observable
public final class PushModel {
    /// What only a phone has.
    public struct Phone {
        public enum Permission: Sendable { case notAsked, allowed, denied }

        public var permission: () async -> Permission
        /// Asks the person, the first time; says whether it is allowed.
        public var askPermission: () async -> Bool
        /// Registers with Apple, for what it calls this phone, in hex.
        public var token: () async throws -> String
        /// Registers with Apple no more.
        public var forgetToken: () -> Void
        public let app: String
        /// Whether this copy of the app is one Apple notifies from its sandbox.
        public let isSandbox: Bool

        public init(
            permission: @escaping () async -> Permission, askPermission: @escaping () async -> Bool,
            token: @escaping () async throws -> String, forgetToken: @escaping () -> Void, app: String, isSandbox: Bool
        ) {
            self.permission = permission
            self.askPermission = askPermission
            self.token = token
            self.forgetToken = forgetToken
            self.app = app
            self.isSandbox = isSandbox
        }
    }

    /// Where a gateway gets the plugin.
    public typealias Plugin = GatewayPlugin.Source

    /// What turning on is doing just now.
    public enum Step: Equatable, Sendable { case looking, permission, installing, restarting, registering }

    /// Why it did not turn on.
    public enum Problem: Equatable, Sendable {
        /// The gateway has no way to take a plugin, or is not allowed to.
        case notPossible
        /// Its plugin has no relay to send to.
        case noRelay
        /// The relay would not have this phone.
        case refused
        case notInstalled
        case didNotComeBack
        /// Apple, the relay or the gateway.
        case notReached
    }

    public private(set) var step: Step?
    public private(set) var problem: Problem?
    /// The gateway has no plugin yet, or one older than this app needs, and the person is
    /// asked before it is put there.
    public var asksToInstall = false
    /// What this app needs of the plugin is on the gateway's disk, and Hermes's gateway is proved
    /// to run an older one: Hermes has to restart for its bots to take it up. Or, where the plugin
    /// cannot say what runs, Hermes said so itself, answering this app's own install in this run.
    /// Notifications go on working with the old one meanwhile. Never kept on the device.
    public private(set) var restartWaits = false
    /// The person is to be asked once, for this update, whether to restart Hermes now.
    public private(set) var asksToRestart = false
    /// Settings is in front, where the restart is offered already: nothing is asked over it,
    /// and what it shows counts as asked.
    public var isInSettings = false {
        didSet {
            if isInSettings, asksToRestart { noteAsked() }
            // Settings says it as well.
            if isInSettings { restartFailed = nil }
        }
    }
    /// A restart the person asked for from the alert went wrong: said where they stood, once.
    public private(set) var restartFailed: Problem?
    /// What iOS allows; nil until it has been asked.
    private var permission: Phone.Permission?
    private var registration: PushRegistration?

    /// Turned off in iOS's own Settings.
    public var isDenied: Bool { permission == .denied }
    /// How the switch stands: on only where something would come of it.
    public var isOn: Bool {
        if let step { return step != .looking }
        return registration != nil && permission ?? .allowed == .allowed && problem != .refused
    }
    /// Only hand an ActivityKit token to the current gateway after this load has verified
    /// and registered its pairing. A saved registration may belong to an earlier gateway.
    public var activityRegistration: PushRegistration? {
        guard let registration, checkedLoad == roster.loadCount, checked == registration.gateway,
              permission == .allowed, problem != .refused else { return nil }
        return registration
    }

    /// Whether the current gateway connection still needs a full `connected()` registration check
    /// (new gateway load or a previous launch/connect check never finished registering).
    public var needsConnectionCheck: Bool {
        store.registration != nil && (checked == nil || checkedLoad != roster.loadCount)
    }

    /// Whether the switch can be moved.
    public var isBusy: Bool { step != nil }
    /// Whether this copy of the app knows where a gateway gets the plugin, and which one;
    /// without both there is nothing to turn on.
    public var isOffered: Bool { plugin != nil }

    private let roster: RosterModel
    private let store: any PushStoring
    private let phone: Phone
    private let plugin: GatewayPlugin?
    private let register: (PushRegistration) async throws -> Void
    private let leave: (PushRegistration) async throws -> Void
    private let restartDelays: [Duration]
    /// Counts times it was turned off, so that nothing begun before goes on.
    private var offs = 0
    private var isChecking = false
    /// A look asked for while another was under way: whether it was the connection's, which
    /// registers and may turn off, or only the app coming to the front.
    private var checkAgain: Bool?
    /// Callers waiting for an in-flight check (and any queued connection retry) to finish.
    private var checkWaiters: [CheckedContinuation<Void, Never>] = []
    /// A newer plugin is being put on the gateway behind the switch, which stays as it is: the
    /// count of times turned off when it began. One begun before a turn off writes nothing more.
    private var updating: Int?
    /// The gateway that notifications have been verified and registered for in this run, by the
    /// id they are kept by, and the roster load that proved it.
    private var checked: String?
    private var checkedLoad: Int?
    /// The gateway on which a restart is owed, by the same id.
    private var owedOn: String?
    /// The gateway on which Hermes, answering this app's own install of the plugin in this run,
    /// said its gateway had not taken it up. Heeded only while the plugin cannot say what runs;
    /// memory alone, so gone with the app.
    private var saidOwedOn: String?
    /// How long a plugin update tried and not taken for done waits before it is tried again.
    let updateInterval: TimeInterval
    private let now: @Sendable () -> Date
    private var farewells: Task<Void, Never>?
    /// What has been noted to be left since a relay was last asked to let a phone go.
    private var leftSince: [PushRegistration] = []

    public convenience init(
        roster: RosterModel, store: any PushStoring, phone: Phone, plugin: Plugin?, relay: PushRelay = PushRelay(),
        restartDelays: [Duration] = [2, 3, 5, 5, 5, 10, 10, 10, 10].map { .seconds($0) }
    ) {
        self.init(
            roster: roster, store: store, phone: phone, plugin: plugin, restartDelays: restartDelays,
            register: { try await relay.register($0, app: phone.app, sandbox: phone.isSandbox) },
            leave: { try await relay.leave($0) })
    }

    init(
        roster: RosterModel, store: any PushStoring, phone: Phone, plugin: Plugin?, restartDelays: [Duration],
        updateInterval: TimeInterval = 6 * 60 * 60, now: @escaping @Sendable () -> Date = { Date() },
        register: @escaping (PushRegistration) async throws -> Void, leave: @escaping (PushRegistration) async throws -> Void
    ) {
        self.roster = roster
        self.store = store
        self.phone = phone
        self.plugin = plugin.map { GatewayPlugin(name: GatewayClient.pushPluginName, source: $0) }
        self.restartDelays = restartDelays
        self.updateInterval = updateInterval
        self.now = now
        self.register = register
        self.leave = leave
        registration = store.registration
        noteWhatWaits()
    }

    private struct Stopped: Error {}
    private struct NoRelay: Error {}
    /// None answers, and a newer copy is there, turned off or hidden: nothing to put there, and
    /// no restart would turn it on.
    private struct NewerOutOfSight: Error {}
    /// None answers, and what is on disk cannot be had: nothing is put there blind.
    private struct CannotSee: Error {}

    /// What the plugin's route says now, and whether this app's commit is to be put there: over a
    /// copy known to be older, or where none answers and none newer is there, turned off or
    /// hidden. Throws where none answers and what is there cannot be known, or a newer copy is.
    private func lookAtPlugin(on client: GatewayClient, _ plugin: GatewayPlugin) async throws
        -> (found: (pairing: PushPairing, said: GatewayPlugin.Said)?, isOutdated: Bool) {
        let found = try await pushPlugin(from: client)
        do {
            let copy = try await plugin.installed(on: client, said: found?.said)
            guard found != nil || !plugin.isNewer(copy) else { throw NewerOutOfSight() }
            return (found, found == nil || plugin.isOutdated(copy))
        } catch let newer as NewerOutOfSight {
            throw newer
        } catch {
            // What is on disk is not known: nothing is put over it.
            guard found != nil else { throw CannotSee() }
            return (found, false)
        }
    }

    /// Turns notifications on. Where the gateway has no plugin for them, only asks
    /// (`asksToInstall`): `install` goes on from there.
    public func turnOn() async {
        await turnOn(installing: false)
    }

    /// Goes on with turning on, with the person's leave to put the plugin on the gateway.
    public func install() async {
        await turnOn(installing: true)
    }

    private func turnOn(installing: Bool) async {
        guard step == nil, updating != offs, let plugin, let client = roster.webClient, let address = roster.gatewayAddress else { return }
        problem = nil
        asksToInstall = false
        step = .looking
        let begun = offs, load = roster.loadCount
        var failure = Problem.notReached
        do {
            await refreshPermission()
            let install = try await client.install()
            let gateway = install ?? address
            try await goesOn(begun, since: load, install: install)
            guard !isDenied else {
                Telemetry.shared.record(.pushPaired(outcome: .denied))
                DiagnosticLog.shared.record(.push, "permission denied")
                return finish()
            }
            let (found, isOutdated) = try await lookAtPlugin(on: client, plugin)
            var pairing = found?.pairing
            try await goesOn(begun, since: load, install: install)
            // One this put there before and did not see taken up: done, where the plugin proves it.
            if plugin.isRunning(found?.said), [gateway, address].contains(store.unfinished) { try store.keep(unfinished: nil) }
            let isUnfinished = [gateway, address].contains(store.unfinished) || plugin.owesRestart(found?.said)
            guard !(isOutdated || isUnfinished || pairing == nil) || installing else {
                finish()
                asksToInstall = true
                return
            }
            step = .permission
            let isAllowed = await phone.askPermission()
            await refreshPermission()
            try await goesOn(begun, since: load, install: install)
            guard isAllowed else {
                Telemetry.shared.record(.pushPaired(outcome: .denied))
                DiagnosticLog.shared.record(.push, "permission refused")
                return finish()
            }
            if isOutdated || isUnfinished || pairing == nil {
                var installed: PluginInstalled?
                var isStillOutdated = false
                var isOwed = true
                if isOutdated {
                    // Looked at again just before, since the person's answers may have taken a
                    // while: a copy put there meanwhile is not put over.
                    step = .installing
                    failure = .notInstalled
                    let again = try await lookAtPlugin(on: client, plugin)
                    try await goesOn(begun, since: load, install: install)
                    isStillOutdated = again.isOutdated
                    if !isStillOutdated, let found = again.found {
                        // Someone else brought it up to date meanwhile: restarted only for what
                        // was owed before, or what it says is owed now, and not where it proves
                        // the gateway runs it.
                        pairing = found.pairing
                        if plugin.isRunning(found.said) { try store.keep(unfinished: nil) }
                        isOwed = [gateway, address].contains(store.unfinished) || plugin.owesRestart(found.said)
                    }
                }
                if isStillOutdated {
                    try store.keep(unfinished: gateway)
                    try? store.keep(update: PluginUpdateNote(
                        gateway: gateway, reference: plugin.source.reference, tried: now(),
                        isAsked: updateNote(on: gateway, for: plugin)?.isAsked ?? false))
                    installed = try await plugin.install(on: client)
                    try await goesOn(begun, since: load, install: install)
                    // Its own web side takes up a plugin at once. What else of Hermes runs bots,
                    // if anything does, may have to be started again to.
                    do { pairing = try await self.pushPlugin(from: client)?.pairing } catch let none as NoRelay { throw none } catch {}
                }
                let needsRestart = await plugin.needsRestart(after: installed, on: client)
                try await goesOn(begun, since: load, install: install)
                if pairing == nil || isOwed && needsRestart {
                    step = .restarting
                    failure = .didNotComeBack
                    pairing = try await plugin.restart(on: client, delays: restartDelays) { try? await client.pushPairing() }
                    try await goesOn(begun, since: load, install: install)
                }
                try store.keep(unfinished: nil)
            }
            guard let pairing else { throw GatewayError.unexpectedReply(method: "push.pairing") }
            step = .registering
            failure = .notReached
            try await register(pairing, for: gateway, since: load, install: install, begun: begun)
            try await goesOn(begun, since: load, install: install)
            checked = gateway
            checkedLoad = roster.loadCount
            owedOn = nil
            saidOwedOn = nil
            Telemetry.shared.record(.pushPaired(outcome: .ok))
            DiagnosticLog.shared.record(.push, "paired ok")
            finish()
        } catch {
            // Turned off, or the gateway left, meanwhile: whoever did that has seen to it.
            guard begun == offs else { return noteWhatWaits() }
            finish()
            switch error {
            case is Stopped, is CancellationError: break
            case GatewayError.unsupported, GatewayError.unauthorized:
                problem = .notPossible
                Telemetry.shared.record(.pushPaired(outcome: .error))
                DiagnosticLog.shared.record(.push, "pair error: unsupported/unauthorized")
            // It may not.
            case GatewayError.rejected(code: 403, _):
                problem = .notPossible
                Telemetry.shared.record(.pushPaired(outcome: .error))
                DiagnosticLog.shared.record(.push, "pair error: 403")
            case is NoRelay:
                problem = .noRelay
                Telemetry.shared.record(.pushPaired(outcome: .error))
                DiagnosticLog.shared.record(.push, "pair error: no relay")
            case is NewerOutOfSight:
                problem = .notPossible
                Telemetry.shared.record(.pushPaired(outcome: .error))
            case is CannotSee:
                problem = .notInstalled
                Telemetry.shared.record(.pushPaired(outcome: .error))
            case PushRelay.Failure.refused:
                problem = .refused
                Telemetry.shared.record(.pushPaired(outcome: .error))
                DiagnosticLog.shared.record(.push, "pair error: relay refused")
            default:
                problem = failure
                Telemetry.shared.record(.pushPaired(outcome: .error))
                DiagnosticLog.shared.record(.push, "pair error: \(failure)")
            }
        }
        noteWhatWaits()
    }

    private func finish() { step = nil }

    /// What the gateway's plugin gives the phone, and what it says of itself; nil where it has none.
    private func pushPlugin(from client: GatewayClient) async throws -> (pairing: PushPairing, said: GatewayPlugin.Said)? {
        do {
            return try await client.pushPlugin().map { ($0.pairing, GatewayPlugin.Said(version: $0.version, running: $0.running)) }
        } catch GatewayError.rejected(code: 409, _) { throw NoRelay() }
    }

    /// Throws where what was begun is not to go on: turned off since, or another gateway's. The
    /// same gateway reached at another address (LAN ↔ Tailscale) goes on: within one load the
    /// roster only ever moves to an address proved to be the same install, and after a reload it
    /// goes on where the new connection proves the install it began on.
    private func goesOn(_ begun: Int, since load: Int, install: String?) async throws {
        guard begun == offs, roster.phase != .needsSetup else { throw Stopped() }
        if roster.loadCount != load {
            guard let install, let client = roster.webClient, await client.installID == install,
                  begun == offs, roster.phase != .needsSetup else { throw Stopped() }
        }
        try Task.checkCancellation()
    }

    private func register(_ pairing: PushPairing, for gateway: String, since load: Int, install: String?, begun: Int) async throws {
        let token = try await phone.token()
        await farewells?.value
        try await goesOn(begun, since: load, install: install)
        let new = PushRegistration(pairing: pairing, gateway: gateway, token: token)
        // Kept before the relay is asked, so a phone it has registered always knows of it.
        if let old = registration, !Self.same(old, new) { try noteLeft(old) }
        try store.keep(left: store.left.filter { !Self.same($0, new) })
        try store.keep(new)
        do {
            try await register(new)
        } catch {
            if begun != offs {
                turnedOffWhileRegistering(new)
            } else if registration != new {
                // Back to what it was. The relay may have it all the same.
                try? store.keep(registration)
                try? noteLeft(new)
            }
            throw error
        }
        do {
            try await goesOn(begun, since: load, install: install)
        } catch {
            if begun == offs, registration != new { try? store.keep(registration) }
            turnedOffWhileRegistering(new)
            throw error
        }
        registration = new
        sayFarewells()
    }

    /// The relay may have heard that the phone was leaving before it heard that it had come.
    private func turnedOffWhileRegistering(_ new: PushRegistration) {
        try? noteLeft(new)
        sayFarewells()
    }

    /// Turns notifications off, at once. The gateway keeps its plugin, which sends nothing
    /// once no phone is registered.
    public func turnOff() {
        offs += 1
        step = nil
        problem = nil
        asksToInstall = false
        checked = nil
        checkedLoad = nil
        owedOn = nil
        saidOwedOn = nil
        restartFailed = nil
        // What is kept, not what is shown: one still being registered is there too.
        if let old = store.registration { try? noteLeft(old) }
        try? store.keep(nil)
        registration = nil
        phone.forgetToken()
        noteWhatWaits()
        sayFarewells()
    }

    /// What iOS allows, as it now is.
    public func refreshPermission() async {
        permission = await phone.permission()
        noteWhatWaits()
    }

    /// The app has been brought to the front, whether or not its gateway can be reached: iOS
    /// may have been told something else meanwhile, and a relay not told yet that the phone
    /// has left may be there now.
    public func opened() async {
        sayFarewells()
        await refreshPermission()
        leaveIfNeverAsked()
        guard let kept = store.registration else { return }
        // Not yet registered on this load: the initial check failed (gateway or relay unreachable
        // at launch) or the roster switched gateways, so try the full connection check again.
        guard checked != nil, checkedLoad == roster.loadCount else {
            guard roster.phase == .loaded else { return }
            return await check(isConnection: true)
        }
        // On a gateway seen to in this run: an update put off for a while is tried when its time
        // has come, and a restart made some other way meanwhile is seen.
        guard checked == kept.gateway else { return }
        await check(isConnection: false)
    }

    /// The app has been taken off the phone and put back, which keeps what is in the Keychain
    /// and not iOS's leave: off, as it would be anywhere new, and asked about when turned on.
    private func leaveIfNeverAsked() {
        if step == nil, permission == .notAsked, store.registration != nil { turnOff() }
    }

    /// The gateway is connected: if notifications are on, its keys may have changed, and Apple
    /// may call this phone something else. Asked of the relay again, the same changes nothing.
    public func connected() async {
        await refreshPermission()
        leaveIfNeverAsked()
        sayFarewells()
        await check(isConnection: true)
    }

    /// Re-registers the phone with the relay (e.g. after a Live Activity `404 unknown_device`),
    /// awaiting any in-flight check and the queued registration so callers never retry early.
    public func ensureRegisteredForActivity() async -> PushRegistration? {
        await refreshPermission()
        leaveIfNeverAsked()
        sayFarewells()
        await check(isConnection: true, awaitCompletion: true)
        return activityRegistration
    }

    /// One look at a time: one asked for while another is under way is made after it, since
    /// what it would see may have changed, and is the connection's if either asked was.
    /// Pass `awaitCompletion: true` when the caller must wait for the queued registration to land.
    private func check(isConnection: Bool, awaitCompletion: Bool = false) async {
        if isChecking {
            checkAgain = isConnection || checkAgain == true
            if awaitCompletion {
                await withCheckedContinuation { checkWaiters.append($0) }
            }
            return
        }
        isChecking = true
        defer {
            isChecking = false
            noteWhatWaits()
            let waiters = checkWaiters
            checkWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        var isConnection = isConnection
        repeat {
            checkAgain = nil
            await (isConnection ? checkOnce() : lookAgain())
            isConnection = checkAgain ?? false
        } while checkAgain != nil
    }

    /// The app is in front again: only what the plugin says of the update, on the gateway and
    /// with the keys notifications are on for. Anything else, a route that does not answer
    /// included (as while Hermes comes back from a restart), is for the next connection to see to.
    private func lookAgain() async {
        guard step == nil, let kept = store.registration,
              let client = roster.webClient, let address = roster.gatewayAddress else { return }
        let begun = offs, load = roster.loadCount
        do {
            let install = try await client.install()
            let gateway = install ?? address
            try await goesOn(begun, since: load, install: install)
            guard step == nil, [gateway, address].contains(kept.gateway),
                  let found = try await pushPlugin(from: client), found.pairing == kept.pairing
            else { return }
            try await goesOn(begun, since: load, install: install)
            await keepUpToDate(on: client, gateway: kept.gateway, found: found, begun: begun)
        } catch {
            // As it was, until the next time.
        }
    }

    private func checkOnce() async {
        guard step == nil, let kept = store.registration,
              let client = roster.webClient, let address = roster.gatewayAddress else { return }
        let begun = offs, load = roster.loadCount
        do {
            let install = try await client.install()
            let gateway = install ?? address
            try await goesOn(begun, since: load, install: install)
            guard step == nil else { return }
            // Left on from a gateway since left: the app was closed before it could be turned
            // off. One that gave no id when it was turned on may give one now.
            guard [gateway, address].contains(kept.gateway) else { return turnOff() }
            let found = try await pushPlugin(from: client)
            try await goesOn(begun, since: load, install: install)
            guard step == nil else { return }
            // The plugin has been taken off the gateway.
            guard let found else { return turnOff() }
            try await register(found.pairing, for: gateway, since: load, install: install, begun: begun)
            try await goesOn(begun, since: load, install: install)
            // Kept now by the id it gives, where it gave none before. Only mark checked once
            // plugin lookup, relay registration, and gateway identity have all succeeded for this load.
            checked = gateway
            checkedLoad = roster.loadCount
            if step == nil, problem == .refused || problem == .notReached { problem = nil }
            await keepUpToDate(on: client, gateway: gateway, found: found, begun: begun)
        } catch PushRelay.Failure.refused {
            // It may have the phone yet, the next time it is asked.
            if begun == offs, step == nil { problem = .refused }
        } catch {
            // As it was, until the next time.
        }
    }

    // MARK: Keeping the plugin up to date

    /// Where notifications are on, brings the gateway's plugin up to what this app needs, by
    /// itself, where what is there is known to be older: putting it there interrupts nothing.
    /// Not tried again for a while. Then works out whether Hermes must restart for it, which would
    /// interrupt, so that waits for the person (`restartWaits`): from what the plugin says where it
    /// can say what runs, and otherwise from what Hermes answered to the install.
    private func keepUpToDate(
        on client: GatewayClient, gateway: String, found: (pairing: PushPairing, said: GatewayPlugin.Said), begun: Int
    ) async {
        defer { noteWhatWaits() }
        guard let plugin, step == nil, updating != offs, begun == offs, isOn else { return }
        var said = found.said
        let note = updateNote(on: gateway, for: plugin)
        let isDue = note.map { now().timeIntervalSince($0.tried) >= updateInterval } ?? true
        // What is on disk, where it can be known: never put over where it cannot. Turning on
        // waits meanwhile.
        updating = begun
        defer { if updating == begun { updating = nil } }
        if isDue, let copy = try? await plugin.installed(on: client, said: said), begun == offs, step == nil, plugin.isOutdated(copy) {
            // Noted first, so an install that never answers is not tried again at once.
            try? store.keep(update: PluginUpdateNote(
                gateway: gateway, reference: plugin.source.reference, tried: now(), isAsked: note?.isAsked ?? false))
            // Whether it went or not, what the plugin says next is what counts, where it can say.
            // A restart is heeded on Hermes's word only where it said so outright, of a gateway it
            // says is running.
            let installed = try? await plugin.install(on: client)
            guard begun == offs else { return }
            if let installed {
                let isOwed = installed.saysNotTakenUp ? await client.gatewayIsRunning() == true : false
                guard begun == offs else { return }
                saidOwedOn = isOwed ? gateway : nil
            }
            // What the plugin said before the install is no word on what runs now: as it was,
            // until a later look.
            guard let now = try? await pushPlugin(from: client), now.pairing == found.pairing else { return }
            said = now.said
        }
        guard begun == offs, step == nil else { return }
        if said.running == nil {
            owedOn = saidOwedOn == gateway ? gateway : nil
        } else {
            saidOwedOn = nil
            owedOn = plugin.owesRestart(said) ? gateway : nil
        }
    }

    /// Restarts Hermes, with the person's leave, so that its gateway takes up the plugin put there.
    /// The plugin is asked again just before, and nothing is restarted where it no longer says a
    /// restart is owed. Done only once it proves the gateway runs what this app needs; where it
    /// cannot say what runs, and Hermes said a restart was owed, once Hermes says it restarted.
    /// `fromAlert`: asked for in the alert, so what goes wrong is said there too.
    public func restartForUpdate(fromAlert: Bool = false) async {
        guard step == nil, updating != offs, restartWaits, let plugin, let kept = store.registration,
              let client = roster.webClient, let address = roster.gatewayAddress else { return }
        defer { noteWhatWaits() }
        problem = nil
        restartFailed = nil
        noteAsked()
        step = .restarting
        let begun = offs, load = roster.loadCount
        var failure = Problem.notReached
        do {
            // Only the gateway it is owed on, as it is now: the app may be pointed elsewhere.
            let install = try await client.install()
            let gateway = install ?? address
            try await goesOn(begun, since: load, install: install)
            guard [gateway, address].contains(kept.gateway) else { throw Stopped() }
            // On the host the phone was paired with. A plugin taken off since, or one with other
            // keys, was put there by someone else, who has seen to it: nothing is said. Hermes not
            // answering here has most likely not come back from a restart before.
            failure = .didNotComeBack
            guard let now = try await client.pushPlugin(), now.pairing.installKey == kept.pairing.installKey else { throw Stopped() }
            try await goesOn(begun, since: load, install: install)
            let pairing: PushPairing
            if now.running == nil, saidOwedOn == kept.gateway {
                let installKey = kept.pairing.installKey
                pairing = try await plugin.restart(on: client, delays: restartDelays) {
                    try? await client.pushPairing().flatMap { $0.installKey == installKey ? $0 : nil }
                }
            } else {
                // The plugin says what runs: it alone decides from now on.
                saidOwedOn = nil
                guard plugin.owesRestart(GatewayPlugin.Said(version: now.version, running: now.running)) else {
                    owedOn = nil
                    return finish()
                }
                pairing = try await plugin.restartForUpdate(on: client, delays: restartDelays, installKey: kept.pairing.installKey)
            }
            try await goesOn(begun, since: load, install: install)
            owedOn = nil
            saidOwedOn = nil
            step = .registering
            failure = .notReached
            try await register(pairing, for: kept.gateway, since: load, install: install, begun: begun)
            finish()
        } catch {
            if begun == offs {
                finish()
                switch error {
                case is Stopped, is CancellationError: break
                case PushRelay.Failure.refused: problem = .refused
                default: problem = failure
                }
                if fromAlert, !isInSettings { restartFailed = problem }
            }
        }
    }

    /// The person has seen that the restart they asked for went wrong.
    public func noteRestartFailureSeen() { restartFailed = nil }

    /// The person has been asked, or shown, that a restart waits: not asked again for this update.
    public func noteAsked() {
        asksToRestart = false
        guard let plugin, let gateway = store.registration?.gateway else { return }
        var note = updateNote(on: gateway, for: plugin)
            ?? PluginUpdateNote(gateway: gateway, reference: plugin.source.reference, tried: .distantPast)
        guard !note.isAsked else { return }
        note.isAsked = true
        try? store.keep(update: note)
    }

    /// What was noted of this commit of the plugin on that gateway.
    private func updateNote(on gateway: String, for plugin: GatewayPlugin) -> PluginUpdateNote? {
        store.update.flatMap { $0.gateway == gateway && $0.reference == plugin.source.reference ? $0 : nil }
    }

    /// What waits for the person, from what the plugin last said.
    private func noteWhatWaits() {
        guard let plugin, let gateway = store.registration?.gateway, owedOn == gateway else {
            restartWaits = false
            asksToRestart = false
            return
        }
        restartWaits = true
        // Not where notifications are off in iOS's own Settings, which shows no restart either.
        asksToRestart = isOn && step == nil && updateNote(on: gateway, for: plugin)?.isAsked != true
        if isInSettings, asksToRestart { noteAsked() }
    }

    /// The gateway has been left.
    public func disconnected() {
        guard step != nil || store.registration != nil else { return sayFarewells() }
        turnOff()
    }

    // MARK: Relays to be told that the phone has left

    private static func same(_ one: PushRegistration, _ other: PushRegistration) -> Bool {
        one.token == other.token && one.pairing.installKey == other.pairing.installKey && one.pairing.relay == other.pairing.relay
    }

    private func noteLeft(_ old: PushRegistration) throws {
        leftSince.append(old)
        try store.keep(left: store.left.filter { !Self.same($0, old) } + [old])
    }

    /// Tells each relay still to be told, now or the next time the app is opened.
    private func sayFarewells() {
        guard farewells == nil, !store.left.isEmpty else { return }
        farewells = Task { [weak self] in
            var tried: [PushRegistration] = []
            while let self, let old = store.left.first(where: { old in !tried.contains(old) }) {
                tried.append(old)
                // Registered there again since.
                if let now = store.registration, Self.same(now, old) { continue }
                leftSince = []
                var isTold = true
                do { try await leave(old) } catch PushRelay.Failure.refused {} catch { isTold = false }
                // Registered there and turned off again while it was being told: it may have
                // heard that between the two, so it is told once more.
                if leftSince.contains(where: { Self.same($0, old) }) {
                    tried.removeAll { $0 == old }
                } else if isTold {
                    try? store.keep(left: store.left.filter { !Self.same($0, old) })
                }
            }
            self?.farewells = nil
        }
    }
}
