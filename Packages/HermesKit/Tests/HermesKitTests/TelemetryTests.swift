import Foundation
import Testing
@testable import HermesKit

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    var value: Value
    init(_ value: Value) { self.value = value }
    func modify(_ body: (inout Value) -> Void) { lock.withLock { body(&value) } }
    func read() -> Value { lock.withLock { value } }
}

private final class InMemoryPreferenceStore: SyncedPreferenceStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    func readPreference(key: String) throws -> Data? { lock.withLock { storage[key] } }
    func writePreference(_ data: Data, key: String) throws { lock.withLock { storage[key] = data } }
}

struct TelemetryTests {
    private func freshEnv() -> (UserDefaults, URL) {
        let id = UUID().uuidString
        let suite = "TelemetryTests.\(id)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TelemetryTests-\(id)", isDirectory: true)
        return (d, dir)
    }

    @Test func defaultOffRecordsNothingAndCreatesNoClientID() async {
        let (defaults, dir) = freshEnv()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sent = LockedBox<[TelemetryBatch]>([])
        let telemetry = Telemetry(
            defaults: defaults,
            clientIDDirectory: dir,
            endpoint: URL(string: "https://example.invalid/v1/events")!,
            platform: .macos,
            appVersion: "0.6.0",
            osMajor: 15,
            isRuntimeAllowed: true,
            isConsentStorageAllowed: true,
            sender: { batch, _ in
                sent.modify { $0.append(batch) }
                return true
            }
        )

        #expect(!telemetry.isEnabled)
        #expect(!telemetry.hasAnswered)
        telemetry.record(.setupCompleted(method: .icloud, outcome: .success))
        telemetry.record(.spacesOpened(source: .sidebar))
        telemetry.record(.groupSend)
        await telemetry.flushNow()

        #expect(sent.read().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: telemetry.localClientIDFileURL.path))
        #expect(defaults.string(forKey: Telemetry.legacyClientIDKey) == nil)
    }

    @Test func optInUsesBackupExcludedLocalFileAndDeletesImmediatelyOnOptOut() async throws {
        let (defaults, dir) = freshEnv()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Seed a legacy UserDefaults ID and verify it is purged.
        defaults.set(UUID().uuidString, forKey: Telemetry.legacyClientIDKey)

        let sent = LockedBox<[TelemetryBatch]>([])
        let fixedNow = Date(timeIntervalSince1970: 1_797_624_912)
        let telemetry = Telemetry(
            defaults: defaults,
            clientIDDirectory: dir,
            endpoint: URL(string: "https://example.invalid/v1/events")!,
            platform: .ios,
            appVersion: "1.0.2",
            osMajor: 18,
            isRuntimeAllowed: true,
            isConsentStorageAllowed: true,
            now: { fixedNow },
            sender: { batch, _ in
                sent.modify { $0.append(batch) }
                return true
            }
        )
        #expect(defaults.string(forKey: Telemetry.legacyClientIDKey) == nil)

        telemetry.setConsent(enabled: true)
        telemetry.record(.setupCompleted(method: .icloud, outcome: .success, gatewayVersion: .init(parsing: "v0.21.6+abc")))
        await telemetry.flushNow()
        try? await Task.sleep(for: .milliseconds(50))

        let batches = sent.read()
        let events = batches.flatMap(\.events)
        let hasSetup = events.contains { item in
            item.event == "setup_completed"
                && item.props["method"] == "icloud"
                && item.props["gateway_version"] == "0.21"
        }
        let hasAppOpen = events.contains { $0.event == "app_open" }
        #expect(hasSetup)
        #expect(hasAppOpen)
        #expect(batches.first?.platform == "ios")
        #expect(batches.first?.appVersion == "1.0.2")
        #expect(batches.first?.osMajor == 18)
        #expect(events.first?.hourUTC.hasSuffix(":00:00Z") == true)

        // Verify local ID file exists, is NOT in UserDefaults, and is excluded from backups.
        #expect(defaults.string(forKey: Telemetry.legacyClientIDKey) == nil)
        #expect(FileManager.default.fileExists(atPath: telemetry.localClientIDFileURL.path))
        let resourceValues = try telemetry.localClientIDFileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(resourceValues.isExcludedFromBackup == true)
        let firstCID = try String(contentsOf: telemetry.localClientIDFileURL, encoding: .utf8)

        // Opting out immediately deletes local ID file.
        telemetry.setConsent(enabled: false)
        #expect(!FileManager.default.fileExists(atPath: telemetry.localClientIDFileURL.path))

        // Re-enabling generates a fresh clientID.
        telemetry.setConsent(enabled: true)
        telemetry.record(.groupSend)
        await telemetry.flushNow()
        try? await Task.sleep(for: .milliseconds(50))

        let secondCID = try String(contentsOf: telemetry.localClientIDFileURL, encoding: .utf8)
        #expect(secondCID != firstCID)
    }

    @Test func optOutCancelsInFlightFlushTask() async {
        let (defaults, dir) = freshEnv()
        defer { try? FileManager.default.removeItem(at: dir) }
        let started = LockedBox(false)
        let sawCancellation = LockedBox(false)

        let telemetry = Telemetry(
            defaults: defaults,
            clientIDDirectory: dir,
            endpoint: URL(string: "https://example.invalid/v1/events")!,
            isRuntimeAllowed: true,
            isConsentStorageAllowed: true,
            sender: { _, _ in
                started.modify { $0 = true }
                do {
                    try await Task.sleep(for: .seconds(5))
                    return true
                } catch is CancellationError {
                    sawCancellation.modify { $0 = true }
                    return false
                } catch {
                    return false
                }
            }
        )

        telemetry.setConsent(enabled: true)
        telemetry.record(.groupSend)
        telemetry.flush()

        for _ in 0..<40 where !started.read() {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(started.read())

        // Opting out cancels the in-flight transport task immediately.
        telemetry.setConsent(enabled: false)
        for _ in 0..<40 where !sawCancellation.read() {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(sawCancellation.read())
    }

    @Test func unifiedSyncTwoDeviceClockSkewKeepsBothDevicesOffAfterOptOut() async {
        for skewSeconds: Int64 in [0, 60, 600, 3600] {
            let prefStore = InMemoryPreferenceStore()
            let (fastDefaults, fastDir) = freshEnv()
            let (normalDefaults, normalDir) = freshEnv()
            defer {
                try? FileManager.default.removeItem(at: fastDir)
                try? FileManager.default.removeItem(at: normalDir)
            }

            let baseSec: Int64 = 1_700_000_000
            let fastDevice = Telemetry(
                defaults: fastDefaults,
                clientIDDirectory: fastDir,
                isRuntimeAllowed: true,
                isConsentStorageAllowed: true,
                now: { Date(timeIntervalSince1970: Double(baseSec + skewSeconds)) },
                sender: { _, _ in true }
            )
            let normalDevice = Telemetry(
                defaults: normalDefaults,
                clientIDDirectory: normalDir,
                isRuntimeAllowed: true,
                isConsentStorageAllowed: true,
                now: { Date(timeIntervalSince1970: Double(baseSec)) },
                sender: { _, _ in true }
            )

            fastDevice.configure(platform: .macos, syncedPreference: prefStore)
            normalDevice.configure(platform: .ios, syncedPreference: prefStore)

            // 1. Fast device opts in at T + skew.
            fastDevice.setConsent(enabled: true)
            #expect(fastDevice.isEnabled)

            // 2. Normal device reconciles and sees the opt-in.
            normalDevice.reconcileSyncedConsent()
            #expect(normalDevice.isEnabled)

            // 3. Normal device explicitly opts out (stamps T + skew + 1).
            normalDevice.setConsent(enabled: false)
            #expect(!normalDevice.isEnabled)

            // 4. Fast device returns to foreground and reconciles — MUST adopt opt-out and NOT overwrite it!
            fastDevice.reconcileSyncedConsent()
            #expect(!fastDevice.isEnabled)

            // 5. Normal device reconciles again — BOTH stay off!
            normalDevice.reconcileSyncedConsent()
            #expect(!normalDevice.isEnabled)
            #expect(!fastDevice.isEnabled)
        }

        // Equal-timestamp conflict: false wins AND repairs a stale true in the synced store.
        let tieStore = InMemoryPreferenceStore()
        let tieTrue = TelemetryConsent(enabled: true, updatedAtSeconds: 1_700_000_500)
        try? tieStore.writePreference(JSONEncoder().encode(tieTrue), key: "telemetry")
        let (d3, dir3) = freshEnv()
        defer { try? FileManager.default.removeItem(at: dir3) }
        let dev = Telemetry(
            defaults: d3,
            clientIDDirectory: dir3,
            isRuntimeAllowed: true,
            isConsentStorageAllowed: true,
            now: { Date(timeIntervalSince1970: 1_700_000_500) },
            sender: { _, _ in true }
        )
        dev.setConsent(enabled: false)
        dev.configure(platform: .macos, syncedPreference: tieStore)
        #expect(!dev.isEnabled)
        if let repairedData = try? tieStore.readPreference(key: "telemetry"),
           let repaired = try? JSONDecoder().decode(TelemetryConsent.self, from: repairedData) {
            #expect(!repaired.enabled)
        } else {
            Issue.record("Expected tieStore to be repaired to false")
        }

        // Corrupt Int64.max timestamp is safely ignored.
        let corrupt = TelemetryConsent(enabled: true, updatedAtSeconds: Int64.max)
        _ = dev.applyRemoteConsent(corrupt)
        #expect(!dev.isEnabled)
    }

    @Test func optOutWithoutPriorReconcileStillBeatsSkewedRemoteOptIn() {
        let prefStore = InMemoryPreferenceStore()
        let (fastDefaults, fastDir) = freshEnv()
        let (slowDefaults, slowDir) = freshEnv()
        defer {
            try? FileManager.default.removeItem(at: fastDir)
            try? FileManager.default.removeItem(at: slowDir)
        }

        let slow = Telemetry(
            defaults: slowDefaults,
            clientIDDirectory: slowDir,
            isRuntimeAllowed: true,
            isConsentStorageAllowed: true,
            now: { Date(timeIntervalSince1970: 1_700_000_100) },
            sender: { _, _ in true }
        )
        let fast = Telemetry(
            defaults: fastDefaults,
            clientIDDirectory: fastDir,
            isRuntimeAllowed: true,
            isConsentStorageAllowed: true,
            now: { Date(timeIntervalSince1970: 1_700_003_700) },
            sender: { _, _ in true }
        )

        slow.configure(platform: .ios, syncedPreference: prefStore)
        fast.configure(platform: .macos, syncedPreference: prefStore)

        // Slow opts in locally at 100; fast opts in at 3700 (arrives in Keychain).
        slow.setConsent(enabled: true)
        fast.setConsent(enabled: true)

        // Slow explicitly opts out WITHOUT reconciling first -> must still stamp 3701 and beat fast.
        slow.setConsent(enabled: false)
        #expect(!slow.isEnabled)

        fast.reconcileSyncedConsent()
        #expect(!fast.isEnabled)

        slow.reconcileSyncedConsent()
        #expect(!slow.isEnabled)
    }

    @Test func reentrantObserverDuringReconcileDoesNotDeadlock() {
        let prefStore = InMemoryPreferenceStore()
        let (defaults, dir) = freshEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        let telemetry = Telemetry(
            defaults: defaults,
            clientIDDirectory: dir,
            isRuntimeAllowed: true,
            isConsentStorageAllowed: true,
            now: { Date(timeIntervalSince1970: 1_700_000_100) },
            sender: { _, _ in true }
        )
        telemetry.configure(platform: .macos, syncedPreference: prefStore)

        let triggered = LockedBox(false)
        _ = telemetry.observe { snap in
            if snap.isEnabled && !triggered.read() {
                triggered.modify { $0 = true }
                // Re-entering setConsent synchronously from an observer must not deadlock syncLock.
                telemetry.setConsent(enabled: false)
            }
        }

        try? prefStore.writePreference(
            JSONEncoder().encode(TelemetryConsent(enabled: true, updatedAtSeconds: 1_700_000_200)),
            key: "telemetry"
        )
        telemetry.reconcileSyncedConsent()

        #expect(triggered.read())
        #expect(!telemetry.isEnabled)
    }

    @Test func concurrentFlushWaiterWaitsForActiveUpload() async {
        let (defaults, dir) = freshEnv()
        defer { try? FileManager.default.removeItem(at: dir) }
        let uploadFinished = LockedBox(false)
        let waiterFinished = LockedBox(false)
        let waiterSawUploadDone = LockedBox(false)

        let telemetry = Telemetry(
            defaults: defaults,
            clientIDDirectory: dir,
            endpoint: URL(string: "https://example.invalid/v1/events")!,
            isRuntimeAllowed: true,
            isConsentStorageAllowed: true,
            sender: { _, _ in
                try? await Task.sleep(for: .milliseconds(80))
                uploadFinished.modify { $0 = true }
                return true
            }
        )
        telemetry.setConsent(enabled: true)
        telemetry.record(.groupSend)
        telemetry.flush()
        // Second caller joins the in-flight flush (e.g. iOS background task).
        telemetry.flush {
            waiterSawUploadDone.modify { $0 = uploadFinished.read() }
            waiterFinished.modify { $0 = true }
        }

        for _ in 0..<50 where !waiterFinished.read() {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(waiterFinished.read())
        #expect(waiterSawUploadDone.read())
    }

    @Test func appVersionAndGatewayVersionMatchWorkerGrammar() {
        #expect(Telemetry.sanitizeAppVersion("0.6.0") == "0.6.0")
        #expect(Telemetry.sanitizeAppVersion("1.0") == "1.0")
        #expect(Telemetry.sanitizeAppVersion("1") == "1")
        #expect(Telemetry.sanitizeAppVersion("1.2.3.4") == "unknown")
        #expect(Telemetry.sanitizeAppVersion("1..2") == "unknown")
        #expect(Telemetry.sanitizeAppVersion("0.6.0-beta") == "unknown")
        #expect(Telemetry.sanitizeAppVersion(nil) == "unknown")

        #expect(TelemetryEvent.GatewayVersionBucket(parsing: "0.21.6").rawValue == "0.21")
        #expect(TelemetryEvent.GatewayVersionBucket(parsing: "v1.4.0-beta.2+sha").rawValue == "1.4")
        #expect(TelemetryEvent.GatewayVersionBucket(parsing: "https://secret.example.com").rawValue == "unknown")
        #expect(TelemetryEvent.GatewayVersionBucket(parsing: nil).rawValue == "unknown")
    }

    @Test func pluginClassifyNeverLeaksCustomNames() {
        #expect(TelemetryEvent.PluginKind.classify("hermes-bot-push") == .push)
        #expect(TelemetryEvent.PluginKind.classify("hermie-device") == .device)
        #expect(TelemetryEvent.PluginKind.classify("my-private-company-plugin") == .other)
    }
}
