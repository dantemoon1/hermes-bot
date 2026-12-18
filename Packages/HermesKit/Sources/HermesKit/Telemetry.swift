import Foundation

/// Privacy-first, strictly opt-in anonymous telemetry for Hermie.
///
/// Design invariants (auditable in this single file):
/// - **Default off:** Nothing is recorded, queued, persisted, or transmitted until the user
///   explicitly opts in.
/// - **Strict enums only:** Every event name and property value is a closed enum or coarse bucket.
///   Message text, prompts, bot names, URLs, server addresses, IPs, credentials, Health data,
///   and gateway `installID` can never be represented here.
/// - **Backup-excluded local ID:** While opted in, a random UUID is stored only in an app-local
///   file marked `isExcludedFromBackup = true` (never in Keychain, iCloud, `UserDefaults`, or
///   `ui_meta`). Toggling off deletes it immediately and cancels any in-flight send.
/// - **Unified consent (same Apple ID):** Only the `{ enabled, updatedAtSeconds }` boolean
///   preference syncs across your Mac, iPhone, and iPad via iCloud Keychain (`SyncedKeychain`).
///   No remote gateway or server can grant opt-in consent.
public enum TelemetryEvent: Sendable, Equatable {
    public enum SetupMethod: String, Sendable, CaseIterable {
        case icloud, local, install, nearby, qr
        case manualToken = "manual_token"
        case manualPassword = "manual_password"
    }

    public enum SetupOutcome: String, Sendable, CaseIterable {
        case success
        case authFailed = "auth_failed"
        case unreachable, unsupported
        case installFailed = "install_failed"
        case cancelled
    }

    /// Coarse `major.minor` gateway version (e.g. `"0.21"`) or `"unknown"`.
    /// Never retains build hashes, branches, or arbitrary strings.
    public struct GatewayVersionBucket: Sendable, Equatable, Hashable {
        public let rawValue: String

        public static let unknown = GatewayVersionBucket(validated: "unknown")

        private init(validated: String) {
            self.rawValue = validated
        }

        public init(parsing version: String?) {
            guard let version else {
                self.rawValue = "unknown"
                return
            }
            let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
            let core = stripped.prefix { $0 != "+" && $0 != "-" && !$0.isWhitespace }
            let parts = core.split(separator: ".")
            guard parts.count >= 2,
                  let major = Int(parts[0]), (0...999).contains(major),
                  let minor = Int(parts[1]), (0...999).contains(minor) else {
                self.rawValue = "unknown"
                return
            }
            self.rawValue = "\(major).\(minor)"
        }
    }

    public enum SpacesSource: String, Sendable, CaseIterable {
        case sidebar, card, shortcut, other
    }

    public enum SpacesKind: String, Sendable, CaseIterable {
        case page, file, other
    }

    public enum DurationBucket: String, Sendable, CaseIterable {
        case lt10s = "lt_10s"
        case tenTo60s = "10s_60s"
        case oneTo5m = "1m_5m"
        case gt5m = "gt_5m"

        public init(seconds: TimeInterval) {
            switch seconds {
            case ..<10: self = .lt10s
            case ..<60: self = .tenTo60s
            case ..<300: self = .oneTo5m
            default: self = .gt5m
            }
        }
    }

    public enum CatchUpSource: String, Sendable, CaseIterable {
        case banner
        case deepLink = "deep_link"
        case other
    }

    public enum VoiceMode: String, Sendable, CaseIterable {
        case transcribed, audio
    }

    public enum DeviceReadOutcome: String, Sendable, CaseIterable {
        case ok, denied, offline, error
    }

    public enum ReplyCardKind: String, Sendable, CaseIterable {
        case compare, trend, metrics, timeline, places, products
        case email, schedule, reservation, purchase
        case question, approval, other
    }

    public enum PushOutcome: String, Sendable, CaseIterable {
        case ok, denied, error
    }

    public enum RoutineAction: String, Sendable, CaseIterable {
        case created, updated, toggled, deleted
    }

    public enum GoalAction: String, Sendable, CaseIterable {
        case created, updated
        case statusChanged = "status_changed"
        case deleted
    }

    public enum TurnOutcome: String, Sendable, CaseIterable {
        case complete, stopped, failed
    }

    public enum WSDisconnectReason: String, Sendable, CaseIterable {
        case network, auth
        case serverClosed = "server_closed"
        case timeout, background, other
    }

    public enum PluginKind: String, Sendable, CaseIterable {
        case push, device, other

        /// Classifies only Hermie's own plugins; arbitrary user plugin names always become `.other`.
        public static func classify(_ name: String) -> PluginKind {
            let lower = name.lowercased()
            if lower.contains("push") { return .push }
            if lower.contains("device") { return .device }
            return .other
        }
    }

    public enum PluginState: String, Sendable, CaseIterable {
        case on, off, inactive
        case updateAvailable = "update_available"
    }

    case appOpen
    case setupCompleted(method: SetupMethod, outcome: SetupOutcome, gatewayVersion: GatewayVersionBucket = .unknown)
    case spacesOpened(source: SpacesSource)
    case spacesCreated(kind: SpacesKind)
    case spacesClosed
    case browserWatchStarted
    case browserWatchEnded(duration: DurationBucket)
    case catchUpOpened(source: CatchUpSource)
    case catchUpActed
    case groupSend
    case voiceSend(mode: VoiceMode)
    case macDeviceRead(outcome: DeviceReadOutcome)
    case replyCardTap(kind: ReplyCardKind)
    case pushPaired(outcome: PushOutcome)
    case routineManaged(action: RoutineAction)
    case goalEdited(action: GoalAction)
    case turnOutcome(TurnOutcome)
    case wsDisconnect(WSDisconnectReason)
    case pluginStatus(plugin: PluginKind, status: PluginState)

    public var name: String {
        switch self {
        case .appOpen: "app_open"
        case .setupCompleted: "setup_completed"
        case .spacesOpened: "spaces_opened"
        case .spacesCreated: "spaces_created"
        case .spacesClosed: "spaces_closed"
        case .browserWatchStarted: "browser_watch_started"
        case .browserWatchEnded: "browser_watch_ended"
        case .catchUpOpened: "catch_up_opened"
        case .catchUpActed: "catch_up_acted"
        case .groupSend: "group_send"
        case .voiceSend: "voice_send"
        case .macDeviceRead: "mac_device_read"
        case .replyCardTap: "reply_card_tap"
        case .pushPaired: "push_paired"
        case .routineManaged: "routine_managed"
        case .goalEdited: "goal_edited"
        case .turnOutcome: "turn_outcome"
        case .wsDisconnect: "ws_disconnect"
        case .pluginStatus: "plugin_status"
        }
    }

    public var properties: [String: String] {
        switch self {
        case .appOpen, .spacesClosed, .browserWatchStarted, .catchUpActed, .groupSend:
            [:]
        case .setupCompleted(let method, let outcome, let version):
            ["method": method.rawValue, "outcome": outcome.rawValue, "gateway_version": version.rawValue]
        case .spacesOpened(let source):
            ["source": source.rawValue]
        case .spacesCreated(let kind):
            ["kind": kind.rawValue]
        case .browserWatchEnded(let duration):
            ["duration": duration.rawValue]
        case .catchUpOpened(let source):
            ["source": source.rawValue]
        case .voiceSend(let mode):
            ["mode": mode.rawValue]
        case .macDeviceRead(let outcome):
            ["outcome": outcome.rawValue]
        case .replyCardTap(let kind):
            ["kind": kind.rawValue]
        case .pushPaired(let outcome):
            ["outcome": outcome.rawValue]
        case .routineManaged(let action):
            ["action": action.rawValue]
        case .goalEdited(let action):
            ["action": action.rawValue]
        case .turnOutcome(let outcome):
            ["outcome": outcome.rawValue]
        case .wsDisconnect(let reason):
            ["reason": reason.rawValue]
        case .pluginStatus(let plugin, let status):
            ["plugin": plugin.rawValue, "status": status.rawValue]
        }
    }
}

/// Synced consent choice (only the on/off boolean and whole-second UTC timestamp — never `clientID`).
public struct TelemetryConsent: Codable, Sendable, Equatable {
    public var enabled: Bool
    /// Whole Unix seconds since 1970 (avoids 2001↔1970 Double precision drift).
    public var updatedAtSeconds: Int64

    public var updatedAt: Date { Date(timeIntervalSince1970: Double(updatedAtSeconds)) }

    public init(enabled: Bool, updatedAtSeconds: Int64) {
        self.enabled = enabled
        self.updatedAtSeconds = updatedAtSeconds
    }

    public init(enabled: Bool, updatedAt: Date = Date()) {
        self.enabled = enabled
        self.updatedAtSeconds = Int64(updatedAt.timeIntervalSince1970.rounded(.down))
    }

    /// Last-write-wins merge across devices; on an exact tie, `false` (more private) wins.
    public static func newest(_ lhs: TelemetryConsent?, _ rhs: TelemetryConsent?) -> TelemetryConsent? {
        switch (lhs, rhs) {
        case (nil, nil): return nil
        case (let a?, nil): return a
        case (nil, let b?): return b
        case (let a?, let b?):
            if a.updatedAtSeconds > b.updatedAtSeconds { return a }
            if b.updatedAtSeconds > a.updatedAtSeconds { return b }
            return TelemetryConsent(enabled: a.enabled && b.enabled, updatedAtSeconds: a.updatedAtSeconds)
        }
    }
}

/// Device platform reported in the telemetry envelope.
public enum TelemetryPlatform: String, Sendable, CaseIterable {
    case macos, ios, ipados
}

/// Wire payload sent to the Cloudflare D1 telemetry Worker.
public struct TelemetryBatch: Codable, Sendable, Equatable {
    public struct Item: Codable, Sendable, Equatable {
        public let event: String
        public let hourUTC: String
        public let props: [String: String]

        enum CodingKeys: String, CodingKey {
            case event
            case hourUTC = "hour_utc"
            case props
        }
    }

    public let v: Int
    public let cid: String
    public let appVersion: String
    public let platform: String
    public let osMajor: Int
    public let events: [Item]

    enum CodingKeys: String, CodingKey {
        case v, cid, platform, events
        case appVersion = "app_version"
        case osMajor = "os_major"
    }
}

/// Central, thread-safe telemetry recorder.
///
/// Call `Telemetry.shared.record(...)` from any actor or thread. When opted out (the default),
/// calls return immediately after a single lock check with zero allocations and zero network I/O.
public final class Telemetry: @unchecked Sendable {
    public static let defaultEndpoint = URL(string: "https://telemetry.hermiebot.com/v1/events")!
    public static let privacyPolicyURL = URL(string: "https://hermiebot.com/privacy/")!

    public static let enabledKey = "telemetry.enabled"
    public static let askedKey = "telemetry.asked"
    public static let updatedAtKey = "telemetry.updatedAtSeconds"
    /// Legacy key purged on init/opt-out so the local ID never migrates via device backups.
    static let legacyClientIDKey = "telemetry.clientID"
    public static let lastOpenDayKey = "telemetry.lastOpenDay"

    public static let maxBatchSize = 20
    public static let maxQueueSize = 50
    public static let flushIntervalSeconds: TimeInterval = 60
    /// Upper sanity bound on Unix timestamps to prevent `Int64` overflow on monotonic `+ 1`.
    static let maxValidTimestampSeconds: Int64 = 4_102_444_800 // 2100-01-01T00:00:00Z

    public typealias Sender = @Sendable (TelemetryBatch, URL) async -> Bool

    public static let shared = Telemetry()

    private let lock = NSLock()
    /// Serializes reads/writes against `SyncedPreferenceStore` so a stale reconcile repair
    /// can never overwrite a newer opt-out written concurrently by Settings.
    private let syncLock = NSLock()
    private let defaults: UserDefaults
    private let clientIDFileURL: URL
    private let endpoint: URL
    private let sender: Sender
    private let now: @Sendable () -> Date
    private var syncedPreference: (any SyncedPreferenceStore)?

    /// False in automated tests, unbundled `swift run`, offline samples, and debug fixtures.
    private var isRuntimeAllowed: Bool
    /// True only in non-fixture interactive runs where persisting/syncing consent is permitted.
    private var isConsentStorageAllowed: Bool
    private var enabled: Bool
    private var asked: Bool
    private var updatedAtSeconds: Int64?
    private var consentGeneration: UInt64 = 0
    private var platform: TelemetryPlatform
    private var appVersion: String
    private var osMajor: Int
    private var queue: [TelemetryBatch.Item] = []
    private var flushTask: Task<Void, Never>?
    private var flushTaskID: UUID?
    private var flushFinishWaiters: [@Sendable () -> Void] = []
    private var flushTimer: DispatchSourceTimer?
    private var observers: [UUID: @Sendable (TelemetrySnapshot) -> Void] = [:]

    public struct TelemetrySnapshot: Sendable, Equatable {
        public let isEnabled: Bool
        public let hasAnswered: Bool
        public let updatedAtSeconds: Int64?
        public let isRuntimeAllowed: Bool

        public var shouldOfferPrompt: Bool {
            isRuntimeAllowed && !hasAnswered
        }
    }

    public init(
        defaults: UserDefaults? = nil,
        clientIDDirectory: URL? = nil,
        endpoint: URL? = nil,
        platform: TelemetryPlatform? = nil,
        appVersion: String? = nil,
        osMajor: Int? = nil,
        isRuntimeAllowed: Bool? = nil,
        isConsentStorageAllowed: Bool? = nil,
        syncedPreference: (any SyncedPreferenceStore)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        sender: Sender? = nil
    ) {
        let isFixture = Self.isFixtureEnvironment()
        let resolvedDefaults: UserDefaults = defaults ?? (isFixture
            ? (UserDefaults(suiteName: "Hermie.TelemetryFixture.\(UUID().uuidString)") ?? .standard)
            : .standard)
        self.defaults = resolvedDefaults

        let dir = clientIDDirectory ?? Self.defaultClientIDDirectory(isFixture: isFixture)
        self.clientIDFileURL = dir.appendingPathComponent("client-id", isDirectory: false)

        let resolvedEndpoint = endpoint ?? Self.resolveEndpoint()
        self.endpoint = resolvedEndpoint
        self.platform = platform ?? Self.defaultPlatform()
        self.appVersion = Self.sanitizeAppVersion(
            appVersion ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        )
        self.osMajor = osMajor ?? ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        self.isRuntimeAllowed = isRuntimeAllowed ?? Self.detectRuntimeAllowed()
        self.isConsentStorageAllowed = isConsentStorageAllowed ?? !isFixture
        self.syncedPreference = isFixture ? nil : syncedPreference
        self.now = now
        self.sender = sender ?? Self.resolveDefaultSender(isFixture: isFixture)

        // Always purge any legacy UserDefaults copy so the ID cannot migrate via device backups.
        resolvedDefaults.removeObject(forKey: Self.legacyClientIDKey)

        let savedAsked = resolvedDefaults.bool(forKey: Self.askedKey)
        let savedEnabled = savedAsked && resolvedDefaults.bool(forKey: Self.enabledKey)
        let savedTimestamp = (resolvedDefaults.object(forKey: Self.updatedAtKey) as? NSNumber)?.int64Value
        self.asked = savedAsked
        self.enabled = savedEnabled
        self.updatedAtSeconds = savedTimestamp

        if !savedEnabled {
            Self.deleteClientIDFile(at: self.clientIDFileURL)
        }
    }

    // MARK: - Configuration & Sync

    /// Updates runtime metadata and reconciles with the user's iCloud Keychain preference store.
    public func configure(
        platform: TelemetryPlatform? = nil,
        syncedPreference: (any SyncedPreferenceStore)? = nil
    ) {
        lock.withLock {
            if let platform { self.platform = platform }
            if let syncedPreference, self.isConsentStorageAllowed {
                self.syncedPreference = syncedPreference
            }
        }
        reconcileSyncedConsent()
        startTimerIfNeeded()
    }

    /// Re-reads the user's iCloud Keychain consent preference and reconciles (newest wins, `false` wins ties).
    /// Serialized with `setConsent` via `syncLock`; all callbacks execute after releasing `syncLock` to prevent re-entrancy.
    public func reconcileSyncedConsent() {
        let outcome: RemoteApplyOutcome? = syncLock.withLock {
            let store = lock.withLock { isConsentStorageAllowed ? syncedPreference : nil }
            guard let store else { return nil }
            let remote = Self.readSyncedConsent(from: store)
            let genBefore = lock.withLock { consentGeneration }
            let applied = applyRemoteConsentLocked(remote)
            if applied.needsWriteBack {
                let candidate: TelemetryConsent? = lock.withLock {
                    guard consentGeneration == genBefore || !enabled, asked else { return nil }
                    return TelemetryConsent(enabled: enabled, updatedAtSeconds: updatedAtSeconds ?? 0)
                }
                if let candidate {
                    Self.writeSyncedConsent(candidate, to: store)
                }
            }
            return applied
        }
        if let outcome {
            finishRemoteApply(outcome)
        }
    }

    /// Current consent state snapshot for UI binding.
    public var snapshot: TelemetrySnapshot {
        lock.withLock { currentSnapshotLocked() }
    }

    public var isEnabled: Bool {
        lock.withLock { enabled && isRuntimeAllowed }
    }

    public var hasAnswered: Bool {
        lock.withLock { asked }
    }

    /// Monotonic generation bumped on every consent transition (used to ensure duration timers
    /// like Browser Watch never span an opt-out/opt-in boundary).
    public var currentConsentGeneration: UInt64 {
        lock.withLock { consentGeneration }
    }

    public var currentConsent: TelemetryConsent? {
        lock.withLock {
            guard asked else { return nil }
            return TelemetryConsent(enabled: enabled, updatedAtSeconds: updatedAtSeconds ?? 0)
        }
    }

    /// Path of the backup-excluded local `clientID` file (exposed for unit tests).
    public var localClientIDFileURL: URL { clientIDFileURL }

    /// Registers a state observer; returns a token to cancel observation.
    @discardableResult
    public func observe(_ handler: @escaping @Sendable (TelemetrySnapshot) -> Void) -> UUID {
        let id = UUID()
        let snap = lock.withLock { () -> TelemetrySnapshot in
            observers[id] = handler
            return currentSnapshotLocked()
        }
        handler(snap)
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.withLock { _ = observers.removeValue(forKey: id) }
    }

    // MARK: - User Consent Decisions

    /// Records the user's explicit choice from the one-time prompt or Settings toggle.
    /// Reads any existing synced Keychain timestamp under `syncLock` before stamping so an explicit
    /// local opt-out always beats a clock-skewed remote opt-in even without a prior reconcile.
    public func setConsent(enabled newEnabled: Bool) {
        let nowSec = min(Int64(now().timeIntervalSince1970.rounded(.down)), Self.maxValidTimestampSeconds - 1)
        let (snap, observerList, taskToCancel, waitersToFinish, shouldStart) = syncLock.withLock {
            () -> (TelemetrySnapshot, [@Sendable (TelemetrySnapshot) -> Void], Task<Void, Never>?, [@Sendable () -> Void], Bool) in
            let store = lock.withLock { isConsentStorageAllowed ? syncedPreference : nil }
            let remoteSec: Int64? = store
                .flatMap { Self.readSyncedConsent(from: $0) }
                .flatMap { ($0.updatedAtSeconds > 0 && $0.updatedAtSeconds < Self.maxValidTimestampSeconds) ? $0.updatedAtSeconds : nil }

            let (consent, snap, prefStore, observerList, taskToCancel, waiters, shouldStart) = lock.withLock {
                () -> (TelemetryConsent, TelemetrySnapshot, (any SyncedPreferenceStore)?, [@Sendable (TelemetrySnapshot) -> Void], Task<Void, Never>?, [@Sendable () -> Void], Bool) in
                let latestKnown = [self.updatedAtSeconds, remoteSec].compactMap { $0 }.max()
                let stampedSec: Int64
                if let prev = latestKnown, prev < Self.maxValidTimestampSeconds {
                    stampedSec = max(nowSec, prev + 1)
                } else {
                    stampedSec = nowSec
                }
                let consent = TelemetryConsent(enabled: newEnabled, updatedAtSeconds: stampedSec)

                self.asked = true
                self.enabled = newEnabled
                self.updatedAtSeconds = consent.updatedAtSeconds
                self.consentGeneration &+= 1
                if self.isConsentStorageAllowed {
                    self.persistLocalLocked(consent: consent)
                }

                var cancelTask: Task<Void, Never>?
                var waiters: [@Sendable () -> Void] = []
                if !newEnabled {
                    self.queue.removeAll()
                    cancelTask = self.flushTask
                    self.flushTask = nil
                    self.flushTaskID = nil
                    waiters = self.flushFinishWaiters
                    self.flushFinishWaiters.removeAll()
                    Self.deleteClientIDFile(at: self.clientIDFileURL)
                }
                return (
                    consent,
                    self.currentSnapshotLocked(),
                    self.isConsentStorageAllowed ? self.syncedPreference : nil,
                    Array(self.observers.values),
                    cancelTask,
                    waiters,
                    newEnabled && self.isRuntimeAllowed
                )
            }

            if let prefStore {
                Self.writeSyncedConsent(consent, to: prefStore)
            }
            return (snap, observerList, taskToCancel, waiters, shouldStart)
        }

        taskToCancel?.cancel()
        for waiter in waitersToFinish { waiter() }
        for observer in observerList { observer(snap) }

        if shouldStart {
            recordAppOpenIfNeeded()
            startTimerIfNeeded()
            flush()
        } else {
            stopTimer()
        }
    }

    private struct RemoteApplyOutcome: Sendable {
        let changed: Bool
        let needsWriteBack: Bool
        let snapshot: TelemetrySnapshot
        let observers: [@Sendable (TelemetrySnapshot) -> Void]
        let taskToCancel: Task<Void, Never>?
        let waitersToFinish: [@Sendable () -> Void]
        let nowEnabled: Bool
    }

    /// Merges a consent preference from the user's trusted `SyncedKeychain` store.
    /// Returns `true` when the synced store needs to be updated to match the merged winner
    /// (including repairing an equal-timestamp `true` when `false` won the tie).
    @discardableResult
    public func applyRemoteConsent(_ remote: TelemetryConsent?) -> Bool {
        let outcome = applyRemoteConsentLocked(remote)
        finishRemoteApply(outcome)
        return outcome.needsWriteBack
    }

    private func applyRemoteConsentLocked(_ remote: TelemetryConsent?) -> RemoteApplyOutcome {
        // Reject corrupt/overflow timestamps near Int64 bounds; keep legitimate skewed device clocks
        // intact so local `prev + 1` opt-out permanently supersedes them on every device.
        let validRemote: TelemetryConsent? = remote.flatMap {
            ($0.updatedAtSeconds > 0 && $0.updatedAtSeconds < Self.maxValidTimestampSeconds) ? $0 : nil
        }

        return lock.withLock {
            let local: TelemetryConsent? = self.asked
                ? TelemetryConsent(enabled: self.enabled, updatedAtSeconds: self.updatedAtSeconds ?? 0)
                : nil

            guard let winner = TelemetryConsent.newest(local, validRemote) else {
                return RemoteApplyOutcome(
                    changed: false,
                    needsWriteBack: false,
                    snapshot: self.currentSnapshotLocked(),
                    observers: [],
                    taskToCancel: nil,
                    waitersToFinish: [],
                    nowEnabled: false
                )
            }

            // Repair the remote replica whenever it differs from the merged winner (including tie-break).
            let remoteNeedsRepair = (remote != winner)

            let didChange = (!self.asked)
                || (self.enabled != winner.enabled)
                || (self.updatedAtSeconds != winner.updatedAtSeconds)

            var cancelTask: Task<Void, Never>?
            var waiters: [@Sendable () -> Void] = []
            if didChange {
                self.asked = true
                self.enabled = winner.enabled
                self.updatedAtSeconds = winner.updatedAtSeconds
                self.consentGeneration &+= 1
                if self.isConsentStorageAllowed {
                    self.persistLocalLocked(consent: winner)
                }
                if !winner.enabled {
                    self.queue.removeAll()
                    cancelTask = self.flushTask
                    self.flushTask = nil
                    self.flushTaskID = nil
                    waiters = self.flushFinishWaiters
                    self.flushFinishWaiters.removeAll()
                    Self.deleteClientIDFile(at: self.clientIDFileURL)
                }
            }

            return RemoteApplyOutcome(
                changed: didChange,
                needsWriteBack: remoteNeedsRepair,
                snapshot: self.currentSnapshotLocked(),
                observers: Array(self.observers.values),
                taskToCancel: cancelTask,
                waitersToFinish: waiters,
                nowEnabled: winner.enabled && self.isRuntimeAllowed
            )
        }
    }

    private func finishRemoteApply(_ outcome: RemoteApplyOutcome) {
        outcome.taskToCancel?.cancel()
        for waiter in outcome.waitersToFinish { waiter() }
        if outcome.changed {
            for observer in outcome.observers { observer(outcome.snapshot) }
            if outcome.nowEnabled {
                recordAppOpenIfNeeded()
                startTimerIfNeeded()
            } else {
                stopTimer()
            }
        }
    }

    // MARK: - Event Recording

    /// Records a typed telemetry event. Immediate no-op while telemetry is off.
    public func record(_ event: TelemetryEvent) {
        record(event, ifConsentGeneration: nil)
    }

    /// Atomically verifies `isEnabled` and an optional `expectedGeneration` before enqueuing
    /// (ensures duration events never span an opt-out/opt-in boundary).
    public func record(_ event: TelemetryEvent, ifConsentGeneration expectedGeneration: UInt64?) {
        let shouldFlush = lock.withLock { () -> Bool in
            guard isRuntimeAllowed, enabled else { return false }
            if let expectedGeneration, consentGeneration != expectedGeneration { return false }
            let item = TelemetryBatch.Item(
                event: event.name,
                hourUTC: Self.hourUTC(from: now()),
                props: event.properties
            )
            enqueueLocked([item])
            return queue.count >= Self.maxBatchSize
        }
        if shouldFlush { flush() }
    }

    /// Emits `app_open` at most once per local calendar day when opted in.
    public func recordAppOpenIfNeeded() {
        let shouldEmit = lock.withLock { () -> Bool in
            guard isRuntimeAllowed, enabled else { return false }
            let today = Self.localDayString(from: now())
            if defaults.string(forKey: Self.lastOpenDayKey) == today { return false }
            defaults.set(today, forKey: Self.lastOpenDayKey)
            return true
        }
        if shouldEmit {
            record(.appOpen)
        }
    }

    /// Sends any queued events asynchronously. Drops silently on failure; never writes events to disk.
    /// Optional `onFinish` runs once the active or newly started flush settles (so callers like
    /// iOS background tasks stay protected even if a flush was already in flight).
    public func flush(onFinish: (@Sendable () -> Void)? = nil) {
        let immediateFinish = lock.withLock { () -> Bool in
            guard isRuntimeAllowed, enabled else { return true }
            if flushTask != nil {
                if let onFinish { flushFinishWaiters.append(onFinish) }
                return false
            }
            guard !queue.isEmpty else { return true }
            let id = UUID()
            flushTaskID = id
            if let onFinish { flushFinishWaiters.append(onFinish) }
            flushTask = Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                await self.drainQueue(ownerID: id)
            }
            return false
        }
        if immediateFinish {
            onFinish?()
        }
    }

    /// Awaits one complete drain of currently queued events (used by tests and explicit flushes).
    public func flushNow() async {
        await drainQueue(ownerID: nil)
    }

    private func drainQueue(ownerID: UUID?) async {
        // Reconcile synced revocation before transmitting any batch.
        reconcileSyncedConsent()

        while true {
            let step: (batch: TelemetryBatch, url: URL, send: Sender, gen: UInt64)?
            var finishedWaiters: [@Sendable () -> Void] = []

            // Atomically either take the next batch OR release ownership + drain waiters when empty/cancelled,
            // closing any race window where a new event arrives between empty check and ownership release.
            step = lock.withLock { () -> (TelemetryBatch, URL, Sender, UInt64)? in
                if Task.isCancelled || !isRuntimeAllowed || !enabled || queue.isEmpty || (ownerID != nil && flushTaskID != ownerID) {
                    if let ownerID, flushTaskID == ownerID {
                        flushTask = nil
                        flushTaskID = nil
                        finishedWaiters = flushFinishWaiters
                        flushFinishWaiters.removeAll()
                    }
                    return nil
                }
                let count = min(queue.count, Self.maxBatchSize)
                let slice = Array(queue.prefix(count))
                queue.removeFirst(count)
                let cid = clientIDLocked()
                let batch = TelemetryBatch(
                    v: 1,
                    cid: cid,
                    appVersion: appVersion,
                    platform: platform.rawValue,
                    osMajor: osMajor,
                    events: slice
                )
                return (batch, endpoint, sender, consentGeneration)
            }

            guard let (batch, url, send, gen) = step else {
                for waiter in finishedWaiters { waiter() }
                return
            }

            // Re-verify consent generation immediately before handing off to the transport.
            let stillAuthorized = lock.withLock { isRuntimeAllowed && enabled && consentGeneration == gen }
            guard stillAuthorized, !Task.isCancelled else { continue }

            _ = await send(batch, url)
        }
    }

    // MARK: - Internals

    private func currentSnapshotLocked() -> TelemetrySnapshot {
        TelemetrySnapshot(
            isEnabled: enabled && isRuntimeAllowed,
            hasAnswered: asked,
            updatedAtSeconds: updatedAtSeconds,
            isRuntimeAllowed: isRuntimeAllowed
        )
    }

    private func persistLocalLocked(consent: TelemetryConsent) {
        defaults.set(true, forKey: Self.askedKey)
        defaults.set(consent.enabled, forKey: Self.enabledKey)
        defaults.set(NSNumber(value: consent.updatedAtSeconds), forKey: Self.updatedAtKey)
    }

    private func enqueueLocked(_ items: [TelemetryBatch.Item]) {
        queue.append(contentsOf: items)
        if queue.count > Self.maxQueueSize {
            queue.removeFirst(queue.count - Self.maxQueueSize)
        }
    }

    /// Reads or creates the local random UUID in a backup-excluded file (never Keychain, never UserDefaults).
    /// Fails closed to an ephemeral UUID if backup exclusion cannot be established on disk.
    private func clientIDLocked() -> String {
        if let existing = try? String(contentsOf: clientIDFileURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           UUID(uuidString: existing) != nil {
            return existing.lowercased()
        }
        let fresh = UUID().uuidString.lowercased()
        let dir = clientIDFileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var dirValues = URLResourceValues()
            dirValues.isExcludedFromBackup = true
            var mutableDir = dir
            try mutableDir.setResourceValues(dirValues)

            try Data(fresh.utf8).write(to: clientIDFileURL, options: [.atomic])
            var fileValues = URLResourceValues()
            fileValues.isExcludedFromBackup = true
            var mutableFile = clientIDFileURL
            try mutableFile.setResourceValues(fileValues)
        } catch {
            // Fail closed: remove the file if backup exclusion could not be applied.
            Self.deleteClientIDFile(at: clientIDFileURL)
        }
        return fresh
    }

    private static func deleteClientIDFile(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private static func defaultClientIDDirectory(isFixture: Bool) -> URL {
        if isFixture {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("HermieTelemetryFixture-\(UUID().uuidString)", isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("HermieTelemetry", isDirectory: true)
    }

    private func startTimerIfNeeded() {
        lock.withLock {
            guard isRuntimeAllowed, enabled, flushTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + Self.flushIntervalSeconds, repeating: Self.flushIntervalSeconds)
            timer.setEventHandler { [weak self] in self?.flush() }
            timer.resume()
            flushTimer = timer
        }
    }

    private func stopTimer() {
        lock.withLock {
            flushTimer?.cancel()
            flushTimer = nil
        }
    }

    private static func readSyncedConsent(from store: any SyncedPreferenceStore) -> TelemetryConsent? {
        guard let data = try? store.readPreference(key: "telemetry"),
              let decoded = try? JSONDecoder().decode(TelemetryConsent.self, from: data) else {
            return nil
        }
        return decoded
    }

    private static func writeSyncedConsent(_ consent: TelemetryConsent, to store: any SyncedPreferenceStore) {
        guard let data = try? JSONEncoder().encode(consent) else { return }
        try? store.writePreference(data, key: "telemetry")
    }

    private static func resolveDefaultSender(isFixture: Bool) -> Sender {
        if isFixture {
            return { _, _ in false }
        }
        #if DEBUG
        // In Debug builds, never send to production telemetry.hermiebot.com unless explicitly opted into a custom endpoint.
        if ProcessInfo.processInfo.environment["HERMES_BOT_TELEMETRY_URL"] == nil {
            return { _, _ in false }
        }
        #endif
        return defaultSender
    }

    private static func defaultSender(_ batch: TelemetryBatch, _ url: URL) async -> Bool {
        guard !Task.isCancelled, let body = try? JSONEncoder().encode(batch) else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10
        request.httpBody = body
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            return (200..<300).contains(http.statusCode)
        } catch {
            return false
        }
    }

    private static func resolveEndpoint() -> URL {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["HERMES_BOT_TELEMETRY_URL"],
           let url = URL(string: raw),
           let scheme = url.scheme?.lowercased(),
           scheme == "https" || scheme == "http" {
            return url
        }
        #endif
        return defaultEndpoint
    }

    private static func defaultPlatform() -> TelemetryPlatform {
        #if os(macOS)
        return .macos
        #else
        return .ios
        #endif
    }

    static func isFixtureEnvironment() -> Bool {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil { return true }
        if !(env["HERMES_BOT_STORE"] ?? "").isEmpty { return true }
        #if DEBUG && targetEnvironment(simulator)
        let d = UserDefaults.standard
        if d.bool(forKey: "HermieSetupFixture")
            || d.bool(forKey: "HermieConnectionsFixture")
            || d.bool(forKey: "HermieCompanionFixture")
            || (1024...65535).contains(d.integer(forKey: "pretendPort")) {
            return true
        }
        #endif
        return false
    }

    static func detectRuntimeAllowed() -> Bool {
        if isFixtureEnvironment() { return false }
        #if os(macOS)
        // Skip plain `swift run` during local development; only bundled `.app` sends telemetry.
        if Bundle.main.bundleURL.pathExtension != "app" { return false }
        #endif
        return true
    }

    /// Matches the Worker's `^(?:unknown|\d{1,3}(?:\.\d{1,3}){0,2})$` grammar strictly.
    public static func sanitizeAppVersion(_ raw: String?) -> String {
        guard let raw else { return "unknown" }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "unknown" }
        let parts = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count),
              parts.allSatisfy({ (1...3).contains($0.count) && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }) else {
            return "unknown"
        }
        return cleaned
    }

    static func hourUTC(from date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let comps = cal.dateComponents([.year, .month, .day, .hour], from: date)
        return String(
            format: "%04d-%02d-%02dT%02d:00:00Z",
            comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1, comps.hour ?? 0
        )
    }

    private static func localDayString(from date: Date) -> String {
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }
}

/// Optional cross-device preference store for syncing the consent boolean only (never `clientID`).
public protocol SyncedPreferenceStore: Sendable {
    func readPreference(key: String) throws -> Data?
    func writePreference(_ data: Data, key: String) throws
}

/// Prompt presentation state & copy shared by Mac, iPhone, and iPad.
public enum TelemetryCopy {
    public static let promptTitle = "Help improve Hermie?"
    public static let promptBody = "Share anonymous usage and error info—which features you use, setup outcomes, and app error codes—to help fix bugs and shape Hermie."
    public static let promptPrivacyNote = "We never read your chats, prompts, logs, or server addresses. You can change this anytime in Settings."
    public static let declineButton = "No Thanks"
    public static let acceptButton = "Share Usage Data"
    public static let macAcceptButton = "Share"
    public static let privacyPolicyLabel = "Privacy Policy"
    public static let settingsToggleTitle = "Share anonymous usage data"
    public static let settingsToggleSummary = "Sends only feature counts, setup outcomes, and error codes. Never chats, prompts, logs, or server addresses."
    public static let shareDiagnosticsTitle = "Share Diagnostics…"
    public static let shareDiagnosticsSummary = "Review the last 200 scrubbed app events before copying or sharing."
}
