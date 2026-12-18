import Foundation
import HermesKit
import Testing
@testable import HermesBotCore

private final class TestPreferenceStore: SyncedPreferenceStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    func readPreference(key: String) throws -> Data? { lock.withLock { storage[key] } }
    func writePreference(_ data: Data, key: String) throws { lock.withLock { storage[key] = data } }
}

@MainActor
struct TelemetryModelTests {
    private func makeModel(store: TestPreferenceStore? = nil) -> (TelemetryModel, URL) {
        let id = UUID().uuidString
        let defaults = UserDefaults(suiteName: "TelemetryModelTests.\(id)")!
        defaults.removePersistentDomain(forName: "TelemetryModelTests.\(id)")
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TelemetryModelTests-\(id)", isDirectory: true)
        let telemetry = Telemetry(
            defaults: defaults,
            clientIDDirectory: dir,
            endpoint: URL(string: "https://example.invalid/v1/events")!,
            platform: .ios,
            appVersion: "1.0",
            osMajor: 18,
            isRuntimeAllowed: true,
            isConsentStorageAllowed: true,
            syncedPreference: store,
            sender: { _, _ in true }
        )
        return (TelemetryModel(telemetry: telemetry), dir)
    }

    @Test func acceptFollowedBySheetDismissalKeepsOptIn() {
        let store = TestPreferenceStore()
        let (model, dir) = makeModel(store: store)
        defer { try? FileManager.default.removeItem(at: dir) }

        model.considerPrompt(isReady: true)
        #expect(model.isShowingPrompt)

        // Simulates tapping "Share Usage Data" then SwiftUI invoking the sheet binding setter with false.
        model.answerPrompt(share: true)
        model.dismissPromptIfUnanswered()

        #expect(!model.isShowingPrompt)
        #expect(model.isEnabled)
        #expect(model.telemetry.isEnabled)
        #expect(model.hasAnswered)
    }

    @Test func remoteAcceptClosingSheetNeverGetsOverwrittenByDismiss() throws {
        let store = TestPreferenceStore()
        let (model, dir) = makeModel(store: store)
        defer { try? FileManager.default.removeItem(at: dir) }

        model.considerPrompt(isReady: true)
        #expect(model.isShowingPrompt)

        // Another device accepts via iCloud Keychain while the sheet is visible.
        let remote = TelemetryConsent(enabled: true, updatedAt: Date())
        try store.writePreference(JSONEncoder().encode(remote), key: "telemetry")
        model.appBecameActive()
        // SwiftUI sheet binding setter fires as the sheet closes.
        model.dismissPromptIfUnanswered()

        #expect(!model.isShowingPrompt)
        #expect(model.isEnabled)
        #expect(model.telemetry.isEnabled)
    }

    @Test func swipeDismissWhileUnansweredRecordsDeclineOnce() {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }

        model.considerPrompt(isReady: true)
        #expect(model.isShowingPrompt)

        model.dismissPromptIfUnanswered()
        #expect(!model.isShowingPrompt)
        #expect(model.hasAnswered)
        #expect(!model.isEnabled)

        // Never shows again on subsequent readiness triggers.
        model.considerPrompt(isReady: true)
        #expect(!model.isShowingPrompt)
    }

    @Test func diagnosticsSnapshotAlwaysCarriesFreshReport() {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        let snap = model.makeDiagnosticsSnapshot()
        #expect(snap.report.contains("Hermie Diagnostics"))
    }
}
