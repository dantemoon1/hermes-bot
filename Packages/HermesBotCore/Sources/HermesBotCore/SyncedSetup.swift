import Foundation
import HermesKit

/// A gateway from the person's iCloud Keychain, as setup offers it.
public struct SyncedOffer: Equatable, Identifiable, Sendable {
    public enum State: Equatable, Sendable {
        /// Not asked yet whether it can be reached.
        case looking
        case ready
        /// Nothing answers there from here: a home address, away from home.
        case unreachable
        /// What opens it has not been saved, or has yet to arrive.
        case needsSignIn
        /// What was saved no longer opens it.
        case refused
    }

    public let gateway: SyncedGateway
    public let state: State
    /// What it asks for, where it answered.
    let found: GatewayProbe.Found?
    /// The same Hermes saved under other addresses: one row, using the address that works.
    var others: [SyncedGateway] = []
    /// Stays the same while the address the row uses changes, so a selection holds.
    public var id: String { gateway.installID.map { "install-\($0)" } ?? gateway.address }
    /// Every address the row stands for.
    public var addresses: [String] { [gateway.address] + others.map(\.address) }

    public var detail: String {
        switch state {
        case .unreachable: "Can't be reached from here"
        case .needsSignIn: "Sign in required"
        case .refused: gateway.way == .token ? "Token wasn't accepted" : "Password wasn't accepted"
        case .looking, .ready:
            if gateway.name != nil, let label = GatewayEndpoint(gateway.address)?.label { "\(label) · Saved in iCloud" } else { "Saved in iCloud" }
        }
    }
}

/// A sign-in for setup to open on.
public struct SignInAsked: Equatable, Sendable {
    public let found: GatewayProbe.Found
    /// Nil where the gateway takes no password now.
    public let username: String?
    /// To the gateway already in use, whose sign-in has ended: it can be backed out of.
    public let again: Bool
}

/// How connecting to a synced gateway went.
public enum SyncedOutcome: Equatable, Sendable {
    case connected
    /// It answered, and the person must sign in: with a password where there is a username,
    /// though it may be empty, and otherwise with whatever else the server takes.
    case asks(GatewayProbe.Found, username: String?, notice: String?)
    case failed(String)
}

extension RosterModel {
    /// The gateway saved here is in iCloud Keychain too.
    public var isSynced: Bool { keepsSynced && store.address != nil && store.sharedAddress == store.address }

    /// Whether a password given to a server would be kept in iCloud Keychain.
    public func keepsPassword(for found: GatewayProbe.Found) -> Bool {
        syncs(found.endpoint.baseURL.absoluteString)
    }

    /// The gateway this device may connect to by itself: the first of those that answer, less
    /// those already tried, if the person has not disconnected here.
    public func syncedToTake(after tried: Set<SyncedGateway.ID> = []) -> SyncedGateway? {
        guard !store.leftSynced else { return nil }
        return syncedOffers.first { $0.state == .ready && !tried.contains($0.gateway.id) }?.gateway
    }

    /// Reads what is in iCloud Keychain, and asks each gateway whether it can be reached from
    /// here. Nothing secret is sent in the asking.
    public func lookForSynced() async {
        guard keepsSynced else { return }
        let gateways = await keeper.allSynced()
        // Offered at once: one that does not answer takes a while to be known not to.
        if syncedOffers.isEmpty { syncedOffers = Self.oneRowPerServer(gateways.map { SyncedOffer(gateway: $0, state: .looking, found: nil) }) }
        // All asked at once: one that does not answer takes a while to be given up on.
        let looks = gateways.map { gateway in (gateway, Task { await Self.look(for: gateway) }) }
        var offers: [SyncedOffer] = []
        for (gateway, look) in looks { offers.append(offer(gateway, found: await look.value)) }
        // One taken out meanwhile does not come back for being asked about before.
        let left = Set(await keeper.allSynced().map(\.address))
        offers.removeAll { !left.contains($0.gateway.address) }
        offers = Self.oneRowPerServer(offers)
        if offers != syncedOffers { syncedOffers = offers }
    }

    /// Addresses that are the same Hermes, by the install id it gives, become one row: the
    /// one signed in to and answering, else the most recently used. `offers` come last used first.
    nonisolated static func oneRowPerServer(_ offers: [SyncedOffer]) -> [SyncedOffer] {
        func rank(_ state: SyncedOffer.State) -> Int {
            switch state {
            case .ready: 0
            case .needsSignIn: 1
            case .refused: 2
            case .looking: 3
            case .unreachable: 4
            }
        }
        var rows: [SyncedOffer] = []
        var rowOf: [String: Int] = [:]
        for offer in offers {
            guard let install = offer.gateway.installID ?? offer.found?.installID else {
                rows.append(offer)
                continue
            }
            guard let at = rowOf[install] else {
                rowOf[install] = rows.count
                rows.append(offer)
                continue
            }
            let current = rows[at]
            let group = [current.gateway] + current.others + [offer.gateway]
            var best = rank(offer.state) < rank(current.state) ? offer : current
            best.others = group.filter { $0.address != best.gateway.address }
            rows[at] = best
        }
        return rows
    }

    nonisolated private static func look(for gateway: SyncedGateway) async -> GatewayProbe.Found? {
        // Saved before plain http out onto the internet was refused: of no use now, so
        // another address of the same server is the one offered.
        guard let endpoint = GatewayEndpoint(gateway.address), await GatewayProbe.mayCarryToken(to: endpoint),
              case .found(let found) = await GatewayProbe.look(atExactly: endpoint) else { return nil }
        // On another network its address may be another Hermes's, which is sent nothing.
        if let id = gateway.installID, found.installID != id { return nil }
        return found
    }

    private func offer(_ gateway: SyncedGateway, found: GatewayProbe.Found?) -> SyncedOffer {
        let state: SyncedOffer.State
        if found == nil {
            state = .unreachable
        } else if let secret = gateway.secret {
            state = refusedSecrets[gateway.address] == secret ? .refused : .ready
        } else {
            state = .needsSignIn
        }
        return SyncedOffer(gateway: gateway, state: state, found: found)
    }

    private func learned(_ gateway: SyncedGateway, found: GatewayProbe.Found?) {
        guard let at = syncedOffers.firstIndex(where: { $0.gateway.address == gateway.address }) else { return }
        var offer = offer(gateway, found: found)
        offer.others = syncedOffers[at].others
        if syncedOffers[at] != offer { syncedOffers[at] = offer }
    }

    /// The load a gateway from iCloud is taken up in, and the count of changes to what is
    /// saved as that began: neither has moved on unless something else is wanted now.
    public struct TakingUp: Sendable {
        let load: Int
        let generation: Int
    }

    static let takenOut = "It's no longer in iCloud."

    /// Connects to a synced gateway with what iCloud holds for it.
    public func connect(toSynced offered: SyncedGateway) async -> SyncedOutcome {
        // A row stands for one server: when its address can't be reached, another it was saved under may be.
        let others = syncedOffers.first { $0.gateway.address == offered.address }?.others ?? []
        let load = loadCount
        let first = await connect(toOne: offered)
        guard case .failed = first else { return first }
        // Not after a disconnect or another choice made meanwhile: that was no failure of the address.
        for other in others where load == loadCount {
            let outcome = await connect(toOne: other)
            if case .failed = outcome { continue }
            return outcome
        }
        return first
    }

    private func connect(toOne offered: SyncedGateway) async -> SyncedOutcome {
        let load = loadCount
        // A disconnect from before this counts as a change when its clearing is done.
        await clearing?.value
        // As it is now: what was shown may be a moment old.
        let (current, generation) = await keeper.toTake(offered.address)
        guard let gateway = current else {
            syncedOffers.removeAll { $0.gateway.address == offered.address }
            return .failed("Couldn't connect to \(offered.label). \(Self.takenOut)")
        }
        guard let found = await Self.look(for: gateway) else {
            learned(gateway, found: nil)
            return .failed("Couldn't connect to \(gateway.label). \(GatewayProblem.text(for: GatewayError.notConnected))")
        }
        let taking = TakingUp(load: load, generation: generation)
        // The way in it was connected to by, if the server still takes that.
        let username: String? = switch gateway.way {
        case .token: found.takesToken == false && found.passwordProvider != nil ? "" : nil
        case .password(let name): found.passwordProvider != nil ? name : nil
        }
        let refused = SyncedOutcome.asks(found, username: username, notice: "The saved \(gateway.way == .token ? "token" : "password") for \(gateway.label) no longer works.")
        // Not sent again: a gateway that counts wrong tries would shut the person out.
        if let secret = gateway.secret, refusedSecrets[gateway.address] == secret { return refused }
        let failure: SetUpFailure?
        switch gateway.way {
        case .token:
            guard let token = gateway.secret else { return .asks(found, username: username, notice: nil) }
            failure = await connect(address: gateway.address, token: token, taking: taking)
        case .password(let name):
            guard let password = gateway.secret, found.passwordProvider != nil else { return .asks(found, username: username, notice: nil) }
            failure = await signIn(to: found, username: name, password: password, taking: taking)
        }
        guard let failure else { return .connected }
        guard failure.tokenRefused else { return .failed("Couldn't connect to \(gateway.label). \(failure.text)") }
        refusedSecrets[gateway.address] = gateway.secret
        learned(gateway, found: found)
        return refused
    }

    /// A device with no gateway yet takes up one its person's others connect to: the last one
    /// used of those that answer. Setup comes only when there is none.
    func takeSynced() async {
        if let takingSynced { return await takingSynced.value }
        // Counted now, not once the task is under way: a disconnect may come in between.
        let load = loadCount
        // A task of its own: a window closing part way does not leave it half done.
        let task = Task {
            await lookForSynced()
            for offer in syncedOffers where offer.state == .ready && load == loadCount {
                if await connect(toSynced: offer.gateway) == .connected { return }
            }
            guard load == loadCount else { return }
            // One whose password is not known, and which is there to be given it.
            for offer in syncedOffers where offer.state == .needsSignIn {
                guard let found = offer.found, found.passwordProvider != nil, case .password(let username) = offer.gateway.way else { continue }
                signInAsked = SignInAsked(found: found, username: username, again: false)
                break
            }
            needSetup()
        }
        takingSynced = task
        await task.value
        isTakingSynced = false
        takingSynced = nil
    }

    /// Takes a gateway out of iCloud Keychain, for every device, by every address the same
    /// Hermes was saved under.
    public func removeSynced(_ gateway: SyncedGateway) async {
        let addresses = syncedOffers.first { $0.gateway.address == gateway.address }?.addresses ?? [gateway.address]
        var removed = false
        for address in addresses {
            if (try? await keeper.removeSynced(address)) != nil { removed = true }
        }
        if removed { syncedOffers.removeAll { $0.gateway.address == gateway.address } }
    }

    /// Setup has taken up the sign-in it was asked to open on.
    public func signInTaken() {
        if signInAsked?.again == false { signInAsked = nil }
    }

    // MARK: A sign-in that has ended

    /// The gateway's sign-in has ended, and it is for the person to sign in again.
    public var signInHasEnded: Bool { phase == .failed(GatewayProblem.signInEndedAsking) }

    /// The same, also once Sign In… has found the gateway out of reach.
    public var isToSignInAgain: Bool {
        if case .failed = phase { return signInHasEnded || couldNotSignIn }
        return false
    }

    /// Opens setup on signing in again to the gateway in use.
    public func signInAgain() async {
        guard !isCheckingSignIn, let address = store.address, let endpoint = GatewayEndpoint(address), let username = store.username else { return }
        isCheckingSignIn = true
        defer { isCheckingSignIn = false }
        let probe = await GatewayProbe.look(atExactly: endpoint)
        guard signInHasEnded, store.address == address else { return }
        guard case .found(let found) = probe else {
            couldNotSignIn = true
            return cannotReach()
        }
        findSavedConnections()
        signInAsked = SignInAsked(found: found, username: found.passwordProvider == nil ? nil : username, again: true)
    }

    /// Goes back from signing in again to the gateway as it was.
    public func cancelSignInAgain() { signInAsked = nil }

    /// The gateway no longer takes what this device has for it: what iCloud holds for that
    /// same gateway is tried, which another device may have been given since. Returns
    /// whether something new was saved to connect with.
    func letBackIn() async -> Bool {
        guard keepsSynced, !isThisMac else { return false }
        if let lettingBackIn { return await lettingBackIn.value }
        // Tried a moment ago, and turned away all the same or not answered: it is something else.
        if let letBackInAt, Date().timeIntervalSince(letBackInAt) < 60 { return false }
        let task = Task { await useSynced() }
        lettingBackIn = task
        let isNew = await task.value
        lettingBackIn = nil
        if isNew { letBackInAt = Date() }
        return isNew
    }

    /// When the saved gateway's current address is unreachable (e.g. left home Wi-Fi for Tailscale
    /// or returned to LAN), checks whether iCloud Keychain holds another reachable address for the
    /// exact same Hermes install (`installID`), verifies authentication on it, and switches to it.
    func failoverAddress(knownInstallID: String? = nil) async -> Bool {
        guard keepsSynced, !gatewayIsFixed, !isThisMac else { return false }
        if let failingOver { return await failingOver.value }
        // Avoid ping-ponging between two flaky addresses when a recent failover hasn't connected yet.
        if let failoverAt, Date().timeIntervalSince(failoverAt) < 15 { return false }
        let load = loadCount
        let resolvedInstall: String?
        if let knownInstallID, !knownInstallID.isEmpty {
            resolvedInstall = knownInstallID
        } else {
            resolvedInstall = await webClient?.installID
        }
        let task = Task { await tryAlternateAddress(knownInstallID: resolvedInstall, in: load) }
        failingOver = task
        let switched = await task.value
        if failingOver == task { failingOver = nil }
        if switched && load == loadCount { failoverAt = Date() }
        return switched && load == loadCount
    }

    private func tryAlternateAddress(knownInstallID: String?, in load: Int) async -> Bool {
        let (saved, generation) = await keeper.read()
        guard load == loadCount else { return false }
        let currentAddress: String
        switch saved {
        case .gateway(let gateway): currentAddress = gateway.address
        case .signedIn(let signIn): currentAddress = signIn.address
        case .nothing, .unreadable, .locked, .thisMac: return false
        }
        let all = await keeper.allSynced()
        guard load == loadCount else { return false }
        guard let installID = knownInstallID ?? all.first(where: { $0.address == currentAddress })?.installID,
              !installID.isEmpty
        else { return false }
        let candidates = all.filter { $0.installID == installID && $0.address != currentAddress }
        guard !candidates.isEmpty else { return false }
        let looks = candidates.map { candidate in (candidate, Task { await Self.look(for: candidate) }) }
        defer { for (_, look) in looks { look.cancel() } }
        for (candidate, look) in looks {
            guard load == loadCount else { return false }
            guard let found = await look.value, load == loadCount else { continue }
            guard found.installID == installID else { continue }
            let replacement: GatewayStore.Saved
            switch saved {
            case .gateway(let current):
                guard candidate.way == .token, let endpoint = GatewayEndpoint(candidate.address) else { continue }
                // Prefer the locally working token first (avoiding stale iCloud secrets), falling back
                // to the synced secret for this alternate address if needed.
                var tokensToTry: [(token: String, fromSynced: Bool)] = []
                if !current.token.isEmpty, refusedSecrets[candidate.address] != current.token {
                    tokensToTry.append((current.token, false))
                }
                if let syncedToken = candidate.secret, !syncedToken.isEmpty,
                   syncedToken != current.token, refusedSecrets[candidate.address] != syncedToken {
                    tokensToTry.append((syncedToken, true))
                }
                var verifiedToken: String?
                for attempt in tokensToTry {
                    guard load == loadCount else { return false }
                    guard await GatewayProbe.mayCarryToken(to: endpoint) else { break }
                    let trial = GatewayClient(endpoint: endpoint, token: attempt.token)
                    await trial.connect()
                    do {
                        _ = try await trial.listBots()
                        let trialID = await trial.installID
                        await trial.disconnect()
                        if let trialID, trialID != installID { continue }
                        verifiedToken = attempt.token
                        break
                    } catch GatewayError.unauthorized {
                        await trial.disconnect()
                        if attempt.fromSynced { refusedSecrets[candidate.address] = attempt.token }
                    } catch {
                        await trial.disconnect()
                        break
                    }
                }
                guard let verifiedToken, load == loadCount else { continue }
                replacement = .gateway(SavedGateway(address: candidate.address, token: verifiedToken))
            case .signedIn(let current):
                guard case .password(let username) = candidate.way, username == current.username else { continue }
                // SavedGatewayKeeper.switchAddress preserves the latest refreshToken inside the actor
                // so a concurrent token renewal is never overwritten by a pre-probe snapshot.
                replacement = .signedIn(SavedSignIn(
                    address: candidate.address,
                    provider: current.provider,
                    username: current.username,
                    refreshToken: current.refreshToken
                ))
            case .nothing, .unreadable, .locked, .thisMac:
                return false
            }
            guard load == loadCount else { return false }
            if let switched = try? await keeper.switchAddress(to: replacement, for: generation), switched {
                return load == loadCount
            }
        }
        return false
    }

    private func useSynced() async -> Bool {
        let (saved, generation) = await keeper.read()
        let address: String
        switch saved {
        case .gateway(let gateway): address = gateway.address
        case .signedIn(let signIn): address = signIn.address
        case .nothing, .unreadable, .locked, .thisMac: return false
        }
        guard let synced = await keeper.allSynced().first(where: { $0.address == address }),
              let secret = synced.secret, refusedSecrets[address] != secret, let endpoint = GatewayEndpoint(address),
              let found = await Self.look(for: synced)
        else { return false }
        switch synced.way {
        case .token:
            let gateway = SavedGateway(address: address, token: secret)
            guard saved != .gateway(gateway) else { return false }
            return await (try? keeper.replace(with: .gateway(gateway), for: generation)) ?? false
        case .password(let username):
            guard let provider = found.passwordProvider else { return false }
            @Sendable func mayUse() async -> Bool { await GatewayProbe.mayCarryToken(to: endpoint) }
            guard await mayUse() else { return false }
            letBackInAt = Date()
            do {
                let signedIn = try await GatewaySignIn.signIn(at: endpoint, provider: provider, username: username, password: secret, mayUse: mayUse)
                let signIn = SavedSignIn(address: address, provider: signedIn.provider, username: username, refreshToken: signedIn.refreshToken)
                return try await keeper.replace(with: .signedIn(signIn), for: generation)
            } catch GatewaySignIn.Failure.wrongPassword {
                refusedSecrets[address] = secret
                return false
            } catch {
                return false
            }
        }
    }

    /// Gives iCloud the gateway in use, if it has yet to be given it.
    func shareSaved() {
        guard keepsSynced else { return }
        Task {
            await keeper.shareSaved()
            await keeper.shareInstall()
        }
    }

    /// Gives iCloud the name the gateway now has.
    func shareNickname() {
        guard keepsSynced else { return }
        Task { await keeper.shareNickname() }
    }
}
