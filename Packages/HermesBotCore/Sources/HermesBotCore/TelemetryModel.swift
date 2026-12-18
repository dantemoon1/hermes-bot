import Foundation
import HermesKit

/// Identifiable snapshot of scrubbed Layer 2 diagnostics for `.sheet(item:)` presentation,
/// guaranteeing the sheet always receives the freshly generated report on first open.
public struct DiagnosticsSnapshot: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public let report: String

    public init(report: String) {
        self.report = report
    }
}

/// Main-actor observable bridge for SwiftUI prompts, Settings toggles, and on-demand diagnostics.
///
/// Mirrors `Telemetry.shared` so Mac, iPhone, and iPad views react immediately whenever consent
/// changes locally or arrives from another device via iCloud Keychain (`SyncedKeychain`).
@MainActor
@Observable
public final class TelemetryModel {
    public static let shared = TelemetryModel(telemetry: .shared)

    public private(set) var isEnabled: Bool
    public private(set) var hasAnswered: Bool
    public private(set) var isRuntimeAllowed: Bool
    /// True while the one-time opt-in prompt should be displayed on screen.
    public private(set) var isShowingPrompt = false
    /// Coarse gateway version bucket (`major.minor` or `unknown`) for diagnostics and setup events.
    public private(set) var gatewayVersionBucket: TelemetryEvent.GatewayVersionBucket = .unknown

    public let telemetry: Telemetry
    @ObservationIgnored private var observerToken: UUID?
    @ObservationIgnored private var platform: TelemetryPlatform = {
        #if os(macOS)
        return .macos
        #else
        return .ios
        #endif
    }()
    @ObservationIgnored private var showsForcedPrompt = false

    public init(telemetry: Telemetry) {
        self.telemetry = telemetry
        let snap = telemetry.snapshot
        self.isEnabled = snap.isEnabled
        self.hasAnswered = snap.hasAnswered
        self.isRuntimeAllowed = snap.isRuntimeAllowed

        #if DEBUG
        if ProcessInfo.processInfo.environment["HERMES_BOT_TELEMETRY_PROMPT"] == "now" {
            self.showsForcedPrompt = true
        }
        #endif

        self.observerToken = telemetry.observe { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isEnabled = snapshot.isEnabled
                self.hasAnswered = snapshot.hasAnswered
                self.isRuntimeAllowed = snapshot.isRuntimeAllowed
                if snapshot.hasAnswered && !self.showsForcedPrompt {
                    self.isShowingPrompt = false
                }
            }
        }
    }

    deinit {
        if let token = observerToken {
            telemetry.removeObserver(token)
        }
    }

    /// Configures platform metadata and optional cross-device iCloud Keychain preference sync.
    public func configure(
        platform: TelemetryPlatform,
        syncedPreference: (any SyncedPreferenceStore)? = nil
    ) {
        self.platform = platform
        telemetry.configure(
            platform: platform,
            syncedPreference: syncedPreference
        )
        syncSnapshotFromTelemetry()
        telemetry.recordAppOpenIfNeeded()
        DiagnosticLog.shared.record(.app, "launch (\(platform.rawValue))")
    }

    /// Reconciles cross-device iCloud Keychain consent and records daily `app_open` when the app activates.
    public func appBecameActive() {
        telemetry.reconcileSyncedConsent()
        syncSnapshotFromTelemetry()
        telemetry.recordAppOpenIfNeeded()
    }

    /// Presents the one-time opt-in prompt once the user has settled into the connected roster.
    public func considerPrompt(isReady: Bool) {
        guard isReady else { return }
        telemetry.reconcileSyncedConsent()
        syncSnapshotFromTelemetry()
        if showsForcedPrompt {
            if !isShowingPrompt { isShowingPrompt = true }
            return
        }
        guard telemetry.snapshot.shouldOfferPrompt, !isShowingPrompt else { return }
        isShowingPrompt = true
    }

    /// Records the user's explicit decision from the one-time prompt.
    public func answerPrompt(share: Bool) {
        showsForcedPrompt = false
        isShowingPrompt = false
        telemetry.setConsent(enabled: share)
        syncSnapshotFromTelemetry()
    }

    /// Handles an interactive sheet dismissal (e.g. swipe down on iOS).
    /// No-op if the user already answered via a button or if a synced decision closed the prompt.
    public func dismissPromptIfUnanswered() {
        guard isShowingPrompt else { return }
        isShowingPrompt = false
        guard !showsForcedPrompt, !telemetry.hasAnswered else {
            showsForcedPrompt = false
            return
        }
        telemetry.setConsent(enabled: false)
        syncSnapshotFromTelemetry()
    }

    /// Updates opt-in state from Settings on any surface (syncs via iCloud Keychain).
    public func setEnabled(_ enabled: Bool) {
        showsForcedPrompt = false
        isShowingPrompt = false
        telemetry.setConsent(enabled: enabled)
        syncSnapshotFromTelemetry()
    }

    /// Updates the coarse gateway version observed on the active connection.
    public func updateGatewayVersion(_ raw: String?) {
        let bucket = TelemetryEvent.GatewayVersionBucket(parsing: raw)
        if bucket != .unknown {
            gatewayVersionBucket = bucket
        }
    }

    /// Resets the gateway version bucket when switching or disconnecting from a gateway.
    public func resetGatewayVersion() {
        gatewayVersionBucket = .unknown
    }

    /// Flushes any queued events (e.g. on app backgrounding or termination).
    public func flush(onFinish: (@Sendable () -> Void)? = nil) {
        telemetry.flush(onFinish: onFinish)
    }

    /// Builds a fresh scrubbed Layer 2 diagnostics snapshot for `.sheet(item:)` review before sharing.
    public func makeDiagnosticsSnapshot() -> DiagnosticsSnapshot {
        DiagnosticsSnapshot(report: exportDiagnostics())
    }

    /// Builds the scrubbed plain-text Layer 2 diagnostics report.
    public func exportDiagnostics() -> String {
        DiagnosticLog.shared.exportReport(
            platform: platform,
            gatewayVersion: gatewayVersionBucket
        )
    }

    private func syncSnapshotFromTelemetry() {
        let snap = telemetry.snapshot
        isEnabled = snap.isEnabled
        hasAnswered = snap.hasAnswered
        isRuntimeAllowed = snap.isRuntimeAllowed
        if snap.hasAnswered && !showsForcedPrompt {
            isShowingPrompt = false
        }
    }
}
