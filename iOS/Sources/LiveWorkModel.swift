import ActivityKit
import CryptoKit
import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI
import UIKit

/// Only a random, single-activity handle appears in a widget URL. A tap can
/// navigate to a conversation on this gateway, never perform an action.
struct WorkRoute: Codable, Equatable {
    let id: UUID
    /// A hash of the gateway's scope (`WorkScope`): its install and account, the same
    /// however it is reached, so LAN ↔ Tailscale keeps every activity and its tap.
    let gateway: Data
    let target: PushTarget
    let began: Date

    static func scope(_ key: String) -> Data { Data(SHA256.hash(data: Data(key.utf8))) }

    func matches(_ url: URL, gateway key: String, now: Date) -> Bool {
        url.absoluteString == "hermie-work://open/\(id.uuidString)" && gateway == Self.scope(key)
            && now.timeIntervalSince(began) < 12 * 3600
    }
}

/// What Live Activities are scoped to on one connection: the gateway's URL-independent cache
/// scope (install and account), or its address on a gateway too old to give one.
struct WorkScope: Equatable {
    let load: Int
    let connection: Int
    let key: String
    /// From the install, not the address.
    let proven: Bool

    /// The scope for a new connection. Within one load the roster only ever moves to an address
    /// proved to be the same install, so a proven scope is kept there even when the new
    /// connection cannot say yet; the address is only for a gateway that never gave one.
    static func resolve(found: String?, kept: WorkScope?, load: Int, connection: Int, address: String?) -> WorkScope? {
        if let found { return WorkScope(load: load, connection: connection, key: found, proven: true) }
        if let kept, kept.proven, kept.load == load {
            return WorkScope(load: load, connection: connection, key: kept.key, proven: true)
        }
        return address.map { WorkScope(load: load, connection: connection, key: $0, proven: false) }
    }

    /// Only while it is the scope of the connection in use.
    func current(load: Int, connection: Int) -> String? {
        self.load == load && self.connection == connection ? key : nil
    }
}

/// Keeps the app running from starting an activity until the relay has its first push token,
/// so locking the phone right after sending does not suspend it mid-POST. Each hold is ended
/// once, whichever comes first: the token tracked, the activity ended, or iOS's expiry.
@MainActor
final class TrackHold {
    struct Hooks {
        var begin: @MainActor (_ name: String, _ expired: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
        var end: @MainActor (UIBackgroundTaskIdentifier) -> Void

        static let app = Hooks(
            begin: { name, expired in
                UIApplication.shared.beginBackgroundTask(withName: name) { MainActor.assumeIsolated { expired() } }
            },
            end: { UIApplication.shared.endBackgroundTask($0) })
    }

    static let name = "Hermie.LiveActivityTrack"
    private let taskName: String
    private let hooks: Hooks
    private var held: [String: UIBackgroundTaskIdentifier] = [:]

    init(name: String = TrackHold.name, hooks: Hooks = .app) {
        self.taskName = name
        self.hooks = hooks
    }

    var isHolding: Bool { !held.isEmpty }

    func hold(_ id: String) {
        guard held[id] == nil else { return }
        let task = hooks.begin(taskName) { [weak self] in self?.release(id) }
        // Ended already, by an expiry handled at once, or refused.
        guard task != .invalid, held[id] == nil else { return }
        held[id] = task
    }

    func release(_ id: String) {
        guard let task = held.removeValue(forKey: id) else { return }
        hooks.end(task)
    }

    func releaseAll() {
        for id in Array(held.keys) { release(id) }
    }
}

@MainActor
final class LiveWorkModel {
    typealias Run = Activity<HermieActivity>
    private let relay = PushRelay()
    private let defaults: UserDefaults
    private let holds: TrackHold
    private static let routeKey = "liveWorkRoutes"
    private var routes: [WorkRoute] {
        didSet {
            if routes != oldValue { defaults.set(try? JSONEncoder().encode(routes), forKey: Self.routeKey) }
        }
    }
    private var pendingURL: URL?
    private var observers: [String: Task<Void, Never>] = [:]
    private var observerTokens: [String: UUID] = [:]
    private var unconfirmed: Set<String> = []
    private var registration: PushRegistration?
    // A restored room has a new local start time. Bind it once to the existing
    // activity. A subsequent turn at the same address needs its own token.
    private var bound: [String: Date] = [:]
    private var started: [String: Date] = [:]
    private var checking: [String: Task<Void, Never>] = [:]
    private var delay: Task<Void, Never>?
    private var latest: [ConversationWork] = []
    private var scope: Data?
    /// The scope taps are matched against: only while that of the connection in use.
    private var routeKey: String?
    var onDeviceUnknown: (@MainActor () async -> PushRegistration?)?
    private var foreground = false

    init(defaults: UserDefaults = .standard, background: TrackHold.Hooks = .app) {
        self.defaults = defaults
        holds = TrackHold(hooks: background)
        routes = defaults.data(forKey: Self.routeKey).flatMap { try? JSONDecoder().decode([WorkRoute].self, from: $0) } ?? []
    }

    func open(_ url: URL, on roster: RosterModel) {
        guard url.scheme == "hermie-work" else { return }
        ShareBridge.shared.cancelShortcut()
        pendingURL = url
        navigate(on: roster)
    }

    /// Waits for the connection's scope, which a cold launch or a failover is still resolving.
    private func navigate(on roster: RosterModel) {
        guard let url = pendingURL, roster.phase == .loaded, let routeKey else { return }
        pendingURL = nil
        guard let route = routes.first(where: { $0.matches(url, gateway: routeKey, now: .now) }) else { return }
        let notifications = PhoneNotifications.shared
        notifications.pendingDecision = Self.decision(notifications.pendingDecision, opening: route.target)
        notifications.tapped = route.target
    }

    /// A decision waiting for the same conversation is kept, so its question still gets focus.
    static func decision(_ pending: PhoneNotifications.PendingDecision?, opening target: PushTarget) -> PhoneNotifications.PendingDecision? {
        pending?.target == target ? pending : nil
    }

    struct Snapshot: Equatable {
        let phase: RosterModel.Phase
        /// The connection's `WorkScope` key; nil while it is being resolved.
        let gateway: String?
        let work: [ConversationWork]
        let phone: PushRegistration?
        let scene: ScenePhase
    }

    func reconcile(_ snapshot: Snapshot, on roster: RosterModel) {
        delay?.cancel()
        foreground = snapshot.scene == .active
        if !foreground || snapshot.phase != .loaded {
            for task in checking.values { task.cancel() }
            checking.removeAll()
        }
        routeKey = snapshot.phase == .loaded ? snapshot.gateway : nil
        if snapshot.phase == .needsSetup {
            pendingURL = nil
            for run in Run.activities { end(run) }
            holds.releaseAll()
            for task in observers.values { task.cancel() }
            observers.removeAll()
            observerTokens.removeAll()
            unconfirmed.removeAll()
            bound.removeAll()
            routes = []
            started.removeAll()
            scope = nil
            registration = nil
            latest = []
            return
        }
        // A scope still resolving (cold launch, reconnect or failover) ends nothing.
        guard snapshot.phase == .loaded, let key = snapshot.gateway else { return }
        navigate(on: roster)
        let gateway = WorkRoute.scope(key)
        if scope != gateway { started.removeAll() }
        scope = gateway
        let now = Date()
        routes.removeAll { $0.gateway != gateway || now.timeIntervalSince($0.began) >= 12 * 3600 }
        let previous = latest
        latest = snapshot.work
        let live = Run.activities
        let ids = Set(live.map(\.id))
        bound = bound.filter { ids.contains($0.key) }
        unconfirmed = unconfirmed.intersection(ids)
        for id in checking.keys where !ids.contains(id) {
            checking.removeValue(forKey: id)?.cancel()
        }
        for id in observers.keys where !ids.contains(id) || (registration != nil && snapshot.phone == nil) {
            observers.removeValue(forKey: id)?.cancel()
            observerTokens.removeValue(forKey: id)
            holds.release(id)
        }
        let replacing = registration != snapshot.phone
        registration = snapshot.phone
        // A dismissal is respected until a different run begins in that conversation.
        started = started.filter { key, began in
            latest.contains { $0.target.destination == key && $0.began == began }
        }
        for run in live {
            guard let route = routes.first(where: { $0.id == run.attributes.route }) else {
                end(run)
                continue
            }
            let key = route.target.destination
            if let work = latest.first(where: { $0.target.destination == key }) {
                checking.removeValue(forKey: run.id)?.cancel()
                if let began = bound[run.id], began != work.began {
                    end(run)
                    continue
                }
                bound[run.id] = work.began
                started[key] = work.began
                // On re-entry a newer remote approval can precede our local refresh.
                // Never overwrite it simply because the scene became active.
                if !previous.contains(work) || run.activityState == .stale {
                    update(run, phase: work.needsAnswer ? .waiting : .working)
                }
            } else if roster.workEnded(route.target) {
                end(run)
                continue
            } else if foreground && checking[run.id] == nil {
                verify(run, target: route.target, roster: roster)
            }
            let retry = foreground && unconfirmed.contains(run.id)
            observe(run, route: route, replacing: replacing || retry)
        }
        // ActivityKit needs a foreground launch. Try handing off early on
        // resignation (e.g. lock), otherwise spare quick exchanges the Island.
        guard snapshot.scene != .background, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        var next: TimeInterval?
        for work in latest {
            let key = work.target.destination
            guard started[key] == nil, now.timeIntervalSince(work.began) < 8 * 3600 else { continue }
            let remaining = 8 - now.timeIntervalSince(work.began)
            if remaining > 0 && foreground && !work.needsAnswer {
                next = min(next ?? remaining, remaining)
                continue
            }
            let route = WorkRoute(id: UUID(), gateway: gateway, target: work.target, began: work.began)
            let attributes = HermieActivity(route: route.id, started: work.began, team: key.hasPrefix("group:"),
                                            look: Self.look(for: work.target, on: roster))
            let content = Self.content(work.needsAnswer ? .waiting : .working)
            do {
                // Registration can finish after the activity starts. Request a token
                // now, but never send it anywhere until the gateway is verified.
                let run: Run
                var tokens = true
                do {
                    run = try Run.request(attributes: attributes, content: content, pushType: .token)
                } catch {
                    run = try Run.request(attributes: attributes, content: content, pushType: nil)
                    tokens = false
                }
                routes.append(route)
                bound[run.id] = work.began
                started[key] = work.began
                // Often started as the phone is locked: keep running until push registration
                // arrives and the relay confirms the first token, or the activity ends / expires.
                if tokens { holds.hold(run.id) }
                observe(run, route: route)
            } catch {
                // Authorization, device limits and unsupported widgets must never affect chat.
                if foreground { started[key] = work.began }
            }
        }
        if let next {
            delay = Task { [weak self, weak roster] in
                do { try await Task.sleep(for: .seconds(next)) } catch { return }
                guard let roster else { return }
                self?.reconcile(snapshot, on: roster)
            }
        }
    }

    /// One bot's anonymous face; nil for groups and regular chats, which show Hermie's mark.
    static func look(for target: PushTarget, on roster: RosterModel) -> AvatarLook? {
        guard case .bot(let id) = target, let bot = roster.bots.first(where: { $0.id == id }) else { return nil }
        return roster.look(for: bot)
    }

    /// Local stale window on the phone (60 min); remote updates use the relay's 30 min window
    /// refreshed every 10 min by plugin keepalives while a turn stays active.
    static let staleAfter: TimeInterval = 60 * 60

    private static func content(_ phase: HermieActivity.Phase) -> ActivityContent<HermieActivity.ContentState> {
        ActivityContent(state: .init(phase: phase), staleDate: Date.now.addingTimeInterval(staleAfter))
    }

    private func update(_ run: Run, phase: HermieActivity.Phase) {
        guard run.content.state.phase != phase || run.activityState == .stale else { return }
        let id = run.id, content = Self.content(phase), timestamp = Date()
        Task.detached {
            await Run.activities.first { $0.id == id }?.update(content, timestamp: timestamp)
        }
    }

    /// After process death or a dropped stream, use read-only gateway state
    /// until a live turn takes over. An unavailable host leaves a stale card.
    private func verify(_ run: Run, target: PushTarget, roster: RosterModel) {
        checking[run.id] = Task { [weak self, weak roster] in
            defer { if !Task.isCancelled { self?.checking[run.id] = nil } }
            while !Task.isCancelled, let self, let roster, self.foreground {
                let state = await roster.checkWork(target)
                guard !Task.isCancelled, self.foreground else { return }
                switch state {
                case .ended: self.end(run); return
                case .running: self.update(run, phase: .working)
                case .waiting: self.update(run, phase: .waiting)
                case .unknown:
                    if run.activityState == .stale { self.end(run); return }
                }
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
            }
        }
    }

    private func observe(_ run: Run, route: WorkRoute, replacing: Bool = false) {
        guard let registration, replacing || observers[run.id] == nil else { return }
        let previous = observers[run.id]
        previous?.cancel()
        let id = run.id, holds = holds, owner = UUID(), onDeviceUnknown = onDeviceUnknown
        observerTokens[id] = owner
        observers[id] = Task { [weak self, relay] in
            // Only release the hold if this observer is still the active owner for this activity,
            // so replacing an observer never releases the replacement's hold early.
            defer {
                if self?.observerTokens[id] == owner { holds.release(id) }
            }
            // A delayed DELETE for the old registration must precede the new POST.
            await previous?.value
            guard !Task.isCancelled else { return }
            var activeRegistration = registration
            var last: Data?
            let updates = run.pushTokenUpdates
            if let current = run.pushToken {
                if let confirmed = await Self.track(current, route: route, registration: activeRegistration,
                                                    relay: relay, onDeviceUnknown: onDeviceUnknown) {
                    activeRegistration = confirmed
                    last = current
                    self?.unconfirmed.remove(id)
                    if self?.observerTokens[id] == owner { holds.release(id) }
                } else {
                    self?.unconfirmed.insert(id)
                }
            }
            for await token in updates {
                if Task.isCancelled { break }
                guard token != last else { continue }
                if let last { try? await relay.untrack(activeRegistration, token: last) }
                if let confirmed = await Self.track(token, route: route, registration: activeRegistration,
                                                    relay: relay, onDeviceUnknown: onDeviceUnknown) {
                    activeRegistration = confirmed
                    last = token
                    self?.unconfirmed.remove(id)
                    if self?.observerTokens[id] == owner { holds.release(id) }
                } else {
                    last = nil
                    self?.unconfirmed.insert(id)
                }
            }
            if let last {
                await Task { try? await relay.untrack(activeRegistration, token: last) }.value
            }
        }
    }

    private static func track(
        _ token: Data, route: WorkRoute, registration: PushRegistration, relay: PushRelay,
        onDeviceUnknown: (@MainActor () async -> PushRegistration?)?
    ) async -> PushRegistration? {
        var current = registration
        var reregistered = false
        var networkAttempts = 0
        while true {
            do {
                try Task.checkCancellation()
                try await relay.track(current, token: token, target: route.target, began: route.began)
                return current
            } catch PushRelay.Failure.unreachable {
                guard networkAttempts < 3 else { return nil }
                try? await Task.sleep(for: .seconds(2 << networkAttempts))
                networkAttempts += 1
            } catch is CancellationError {
                return nil
            } catch PushRelay.Failure.refused(404) {
                // Relay pruned the device token: re-register the phone immediately while the
                // background TrackHold is still active, then retry tracking once.
                guard !reregistered, let refreshed = await onDeviceUnknown?() else { return nil }
                reregistered = true
                current = refreshed
            } catch {
                // 409 conflict/older_activity/limit is terminal for this token.
                return current
            }
        }
    }

    private func end(_ run: Run) {
        observers.removeValue(forKey: run.id)?.cancel()
        observerTokens.removeValue(forKey: run.id)
        unconfirmed.remove(run.id)
        checking.removeValue(forKey: run.id)?.cancel()
        holds.release(run.id)
        let id = run.id
        Task.detached {
            await Run.activities.first { $0.id == id }?.end(nil, dismissalPolicy: .immediate)
        }
    }
}
