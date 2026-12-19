import CryptoKit
import Foundation
import HermesBotCore
import HermesKit
import Observation
import UIKit
import WebKit

/// In-app iPhone/iPad `WKWebView` automation engine for Tier 2 remote browser routing (`hermie_phone_browser`).
///
/// - Persistent cookies/logins are isolated per `(gateway scopeKey, bot profile)` via
///   `WKWebsiteDataStore(forIdentifier:)` (completely separate from Safari).
/// - Live `WKWebView` tabs and DOM refs are isolated per `(scopeKey, profile, sessionID)` so
///   concurrent conversations never clobber each other's page state or navigation callbacks, and
///   a previous gateway's authenticated browser can never appear in another gateway's chats.
/// - All automation scripts run in `WKContentWorld.defaultClient` (isolated from page JS) and
///   authoritative URL/title/HTTPS state comes natively from WebKit KVO, never from page scripts.
@MainActor @Observable
final class PhoneBrowserEngine {
    static let shared = PhoneBrowserEngine()

    struct InstanceKey: Hashable, Sendable {
        let scopeKey: String
        let profile: String
        let sessionID: String
    }

    struct SessionSummary: Equatable, Identifiable, Sendable {
        let key: InstanceKey
        var urlString: String
        var title: String
        var isSecure: Bool
        var canGoBack: Bool
        var isBusy: Bool
        var statusText: String
        var takeoverPrompt: String?
        var isUserControlling: Bool
        var lastActivity: Date

        var id: InstanceKey { key }
        var scopeKey: String { key.scopeKey }
        var profile: String { key.profile }
        var sessionID: String { key.sessionID }

        @MainActor var domain: String {
            guard let url = URL(string: urlString), let host = url.host, !host.isEmpty else {
                return "\(Device.name) Browser"
            }
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
    }

    private enum TakeoverOutcome: Sendable {
        case handedBack
        case cancelled
        case interrupted(reason: String)
    }

    private final class NavigationProxy: NSObject, WKNavigationDelegate, WKUIDelegate {
        var activeNavID: UUID?
        var didCommitActiveNav = false
        var onCommit: ((UUID) -> Void)?
        var onFinish: ((UUID) -> Void)?
        var onFail: ((UUID, Error) -> Void)?
        var onAbort: ((UUID) -> Void)?
        var onURLChange: ((String) -> Void)?

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let raw = url.absoluteString
            if navigationAction.targetFrame?.isMainFrame != false {
                if raw == "about:blank" || PhoneBrowserEngine.isAllowedURL(raw) != nil {
                    decisionHandler(.allow)
                } else {
                    decisionHandler(.cancel)
                }
            } else {
                if raw == "about:blank"
                    || raw.hasPrefix("about:srcdoc")
                    || PhoneBrowserEngine.isAllowedURL(raw) != nil
                    || PhoneBrowserEngine.isAllowedSubframeURL(raw) {
                    decisionHandler(.allow)
                } else {
                    decisionHandler(.cancel)
                }
            }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            if let id = activeNavID {
                didCommitActiveNav = true
                onCommit?(id)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if let id = activeNavID {
                onFinish?(id)
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if let id = activeNavID {
                onFail?(id, error)
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if let id = activeNavID {
                onFail?(id, error)
            }
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil,
               let url = navigationAction.request.url,
               PhoneBrowserEngine.isAllowedURL(url.absoluteString) != nil {
                webView.load(navigationAction.request)
            }
            return nil
        }
    }

    private final class Instance {
        let key: InstanceKey
        let storeID: UUID
        let webView: WKWebView
        let proxy: NavigationProxy
        var observations: [NSKeyValueObservation] = []
        var isAttachedToSheet = false
        var idleTask: Task<Void, Never>?
        var pendingOp: Task<String, Never>?
        var lastUsed = Date()

        init(key: InstanceKey, storeID: UUID, webView: WKWebView, proxy: NavigationProxy) {
            self.key = key
            self.storeID = storeID
            self.webView = webView
            self.proxy = proxy
        }
    }

    private struct ActiveTakeover {
        let token: UUID
        let continuation: CheckedContinuation<TakeoverOutcome, Never>
    }

    private static let maxLiveInstances = 4
    private static let idleTimeout: Duration = .seconds(600)
    private static let navigationTimeout: Duration = .seconds(25)

    /// Observable summaries of active in-app browser tabs keyed by `(scopeKey, profile, sessionID)`.
    private(set) var activeSessions: [InstanceKey: SessionSummary] = [:]
    /// Key whose live `WKWebView` is currently shown in the native Watch / Take Control sheet.
    var presentedKey: InstanceKey?

    @ObservationIgnored private var instances: [InstanceKey: Instance] = [:]
    @ObservationIgnored private var offscreenHost: UIView?
    @ObservationIgnored private var activeTakeovers: [InstanceKey: ActiveTakeover] = [:]
    @ObservationIgnored private var clearingScopes: Set<String> = []
    @ObservationIgnored private var isForeground = true

    private init() {}

    // MARK: - Strict URL & DataStore Helpers

    /// Raw ASCII scalar scheme allowlist: permits ONLY `http://` and `https://` with a non-empty host.
    nonisolated static func isAllowedURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4096 else { return nil }
        for scalar in trimmed.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F { return nil }
        }
        guard let colonIdx = trimmed.unicodeScalars.firstIndex(of: ":") else { return nil }
        let schemeScalars = trimmed.unicodeScalars[..<colonIdx]
        guard !schemeScalars.isEmpty, schemeScalars.allSatisfy({ $0.isASCII }) else { return nil }
        let scheme = String(String.UnicodeScalarView(schemeScalars)).lowercased()
        guard scheme == "http" || scheme == "https" else { return nil }
        guard let url = URL(string: trimmed),
              let urlScheme = url.scheme?.lowercased(),
              urlScheme == scheme,
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    nonisolated static func isAllowedSubframeURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colonIdx = trimmed.unicodeScalars.firstIndex(of: ":") else { return false }
        let schemeScalars = trimmed.unicodeScalars[..<colonIdx]
        guard !schemeScalars.isEmpty, schemeScalars.allSatisfy({ $0.isASCII }) else { return false }
        let scheme = String(String.UnicodeScalarView(schemeScalars)).lowercased()
        return scheme == "blob" || scheme == "data"
    }

    /// Deterministic per-(gateway, bot profile) UUID for `WKWebsiteDataStore(forIdentifier:)`.
    nonisolated static func dataStoreIdentifier(scopeKey: String, profile: String) -> UUID {
        let normalizedProfile = profile.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let seed = "hermie.phoneBrowser.v1::\(scopeKey)::\(normalizedProfile.isEmpty ? "default" : normalizedProfile)"
        var bytes = Array(SHA256.hash(data: Data(seed.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    // MARK: - Scoped Lookups & State Updates

    private func updateSession(_ key: InstanceKey, _ mutate: (inout SessionSummary) -> Void) {
        guard var summary = activeSessions[key] else { return }
        mutate(&summary)
        activeSessions[key] = summary
    }

    /// Returns the live browser pill summary strictly for the exact gateway `scopeKey`, `profile`, and `sessionID`.
    /// Never falls back to another chat's tab on the same profile.
    func summary(forScope scopeKey: String?, profile: String, sessionID: String?) -> SessionSummary? {
        guard let scopeKey, !scopeKey.isEmpty,
              let sessionID, !sessionID.isEmpty else { return nil }
        return activeSessions[InstanceKey(scopeKey: scopeKey, profile: profile, sessionID: sessionID)]
    }

    func summary(forKey key: InstanceKey) -> SessionSummary? {
        activeSessions[key]
    }

    func hasActiveSessions(forScope scopeKey: String) -> Bool {
        activeSessions.keys.contains { $0.scopeKey == scopeKey }
    }

    func webView(forKey key: InstanceKey) -> WKWebView? {
        instances[key]?.webView
    }

    private func isFenced(_ key: InstanceKey) -> Bool {
        presentedKey == key
            || activeSessions[key]?.isUserControlling == true
            || activeTakeovers[key] != nil
    }

    // MARK: - Lifecycle & User Control

    func setAppActive(_ active: Bool) {
        isForeground = active
        if !active {
            cancelAllTakeovers(reason: "phone_backgrounded", clearControlIfSheetHidden: true)
            for inst in instances.values {
                if inst.webView.isLoading {
                    inst.webView.stopLoading()
                }
                if let navID = inst.proxy.activeNavID {
                    inst.proxy.onAbort?(navID)
                }
            }
        }
    }

    /// Handles disabling phone browsing, switching gateways, or backgrounding for `scopeKey`.
    func handleScopeDisabled(scopeKey: String, closeLiveViews: Bool) {
        for (key, takeover) in Array(activeTakeovers) where key.scopeKey == scopeKey {
            activeTakeovers.removeValue(forKey: key)
            takeover.continuation.resume(returning: .interrupted(reason: closeLiveViews ? "phone_browser_disabled" : "phone_backgrounded"))
        }
        if closeLiveViews {
            for key in Array(instances.keys) where key.scopeKey == scopeKey {
                closeSession(key: key)
            }
        } else {
            for (key, inst) in instances where key.scopeKey == scopeKey {
                if inst.webView.isLoading {
                    inst.webView.stopLoading()
                }
                if let navID = inst.proxy.activeNavID {
                    inst.proxy.onAbort?(navID)
                }
                updateSession(key) { s in
                    s.isBusy = false
                    s.takeoverPrompt = nil
                    if presentedKey != key {
                        s.isUserControlling = false
                    }
                }
            }
        }
    }

    func openSheet(forKey key: InstanceKey, userControl: Bool = true) {
        guard instances[key] != nil else { return }
        if let previous = presentedKey, previous != key {
            handBackControl(forKey: previous, cancelled: true)
        }
        if userControl {
            updateSession(key) { s in
                s.isUserControlling = true
                s.statusText = "You’re in control"
            }
        }
        presentedKey = key
    }

    func handBackControl(forKey key: InstanceKey, cancelled: Bool) {
        let latestURL = instances[key]?.webView.url?.absoluteString
        let latestTitle = instances[key]?.webView.title
        let latestSecure = instances[key]?.webView.hasOnlySecureContent
        let latestBack = instances[key]?.webView.canGoBack
        if presentedKey == key {
            presentedKey = nil
        }
        updateSession(key) { s in
            s.isUserControlling = false
            s.takeoverPrompt = nil
            if let latestURL, !latestURL.isEmpty { s.urlString = latestURL }
            if let latestTitle { s.title = latestTitle }
            if let latestSecure { s.isSecure = latestSecure }
            if let latestBack { s.canGoBack = latestBack }
            s.statusText = "Ready on \(Device.name)"
        }
        if let takeover = activeTakeovers.removeValue(forKey: key) {
            takeover.continuation.resume(returning: cancelled ? .cancelled : .handedBack)
        }
    }

    func attachToSheet(key: InstanceKey, container: UIView) {
        guard let inst = instances[key] else { return }
        inst.isAttachedToSheet = true
        inst.webView.removeFromSuperview()
        inst.webView.frame = container.bounds
        inst.webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(inst.webView)
    }

    func detachFromSheet(key: InstanceKey) {
        guard let inst = instances[key] else { return }
        inst.isAttachedToSheet = false
        attachOffscreen(inst.webView)
    }

    func closeSession(key: InstanceKey) {
        if let takeover = activeTakeovers.removeValue(forKey: key) {
            takeover.continuation.resume(returning: .cancelled)
        }
        if presentedKey == key {
            presentedKey = nil
        }
        if let inst = instances.removeValue(forKey: key) {
            inst.idleTask?.cancel()
            inst.pendingOp?.cancel()
            if let navID = inst.proxy.activeNavID {
                inst.proxy.onAbort?(navID)
            }
            for obs in inst.observations { obs.invalidate() }
            inst.observations.removeAll()
            inst.webView.stopLoading()
            inst.webView.navigationDelegate = nil
            inst.webView.uiDelegate = nil
            inst.webView.removeFromSuperview()
        }
        activeSessions.removeValue(forKey: key)
    }

    /// Waits for `tasks` to finish up to `timeout` without using `withTaskGroup` (which would
    /// block forever on a WebKit `callAsyncJavaScript` hung inside page JS `while(true){}`).
    /// Returns `true` if all tasks completed within the deadline, or `false` on timeout.
    private static func drainTasks(_ tasks: [Task<Void, Never>], timeout: Duration) async -> Bool {
        guard !tasks.isEmpty else { return true }
        return await withCheckedContinuation { continuation in
            var resumed = false
            func finish(_ completed: Bool) {
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: completed)
            }
            let waiter = Task { @MainActor in
                for t in tasks { await t.value }
                finish(true)
            }
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                waiter.cancel()
                finish(false)
            }
        }
    }

    /// Runs an async closure up to `timeout` without blocking forever if WebKit's IPC stalls.
    private static func runBounded(timeout: Duration, _ operation: @escaping @MainActor @Sendable () async -> Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            var resumed = false
            func finish(_ ok: Bool) {
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: ok)
            }
            let work = Task { @MainActor in
                let ok = await operation()
                finish(ok)
            }
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                work.cancel()
                finish(false)
            }
        }
    }

    /// Clears cookies, storage, and persistent `WKWebsiteDataStore` records for `scopeKey`.
    ///
    /// Fences new browser work for `scopeKey` during deletion, bounds live-operation drain to 2s
    /// so a hung `while(true){}` page can never stall Clear Browser Data or sign-out/reconnect,
    /// wipes data directly via `removeData(ofTypes:allWebsiteDataTypes())`, removes the backing
    /// store with retries, and returns any profile names whose cleanup failed or timed out.
    func clearAllData(scopeKey: String, profiles: [String]) async -> Set<String> {
        clearingScopes.insert(scopeKey)
        defer { clearingScopes.remove(scopeKey) }

        let liveProfiles = instances.keys.filter { $0.scopeKey == scopeKey }.map(\.profile)
        let allProfiles = Set(profiles).union(liveProfiles).union(["default"])

        // 1. Close live WebViews and bound draining any stuck JS operations to 2 seconds.
        var liveOps: [Task<Void, Never>] = []
        for (key, inst) in instances where key.scopeKey == scopeKey {
            if let op = inst.pendingOp {
                liveOps.append(Task { _ = await op.value })
            }
        }
        handleScopeDisabled(scopeKey: scopeKey, closeLiveViews: true)
        _ = await Self.drainTasks(liveOps, timeout: .seconds(2))

        let allTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        var failed: Set<String> = []

        for profile in allProfiles {
            let storeID = Self.dataStoreIdentifier(scopeKey: scopeKey, profile: profile)
            // First wipe cookies, localStorage, IndexedDB, and caches via WebKit's API (bounded).
            let wiped = await Self.runBounded(timeout: .seconds(2)) {
                let store = WKWebsiteDataStore(forIdentifier: storeID)
                await store.removeData(ofTypes: allTypes, modifiedSince: .distantPast)
                return true
            }
            if !wiped {
                failed.insert(profile)
            }
        }

        // Brief yield so WebKit's network process releases the store handles after views tear down.
        try? await Task.sleep(for: .milliseconds(150))

        for profile in allProfiles {
            let storeID = Self.dataStoreIdentifier(scopeKey: scopeKey, profile: profile)
            let removed = await Self.runBounded(timeout: .seconds(2)) {
                for delayMs in [0, 150, 350] {
                    if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
                    do {
                        try await WKWebsiteDataStore.remove(forIdentifier: storeID)
                        return true
                    } catch {
                        // Retry briefly while WebKit network process winds down the released store.
                    }
                }
                return false
            }
            if !removed {
                failed.insert(profile)
            }
        }
        return failed
    }

    // MARK: - Tool Execution Entry Point

    func handle(
        _ request: PhoneBrowserRequest,
        sources: DeviceConnections,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> String? {
        guard isForeground, sources.active, sources.phoneBrowserEnabled, valid(), !Task.isCancelled else {
            return Self.errorJSON(
                "phone_backgrounded",
                message: "Hermie is not open in the foreground or phone browsing is off.",
                fallback: "server",
                dispatched: false
            )
        }

        let scopeKey = sources.scopeKey
        guard !clearingScopes.contains(scopeKey) else {
            return Self.errorJSON(
                "clearing_data",
                message: "Browser data is currently being cleared on this \(Device.name).",
                fallback: "server",
                dispatched: false
            )
        }

        let profile = request.profile.isEmpty ? "default" : request.profile
        let sessionID = request.sessionID.isEmpty ? profile : request.sessionID
        let key = InstanceKey(scopeKey: scopeKey, profile: profile, sessionID: sessionID)

        // Respect user Take Control fence for ALL bot actions including `close`!
        if request.action != "request_takeover", isFenced(key) {
            return Self.errorJSON(
                "user_controlling",
                message: "The user currently has control of the \(Device.name) browser. Call request_takeover to wait for them to finish, or wait until they tap Done.",
                dispatched: false
            )
        }

        if request.action == "close" {
            closeSession(key: key)
            return Self.encodeJSON(["ok": true, "closed": true])
        }

        let inst = getOrCreateInstance(key: key, sources: sources)
        inst.lastUsed = Date()
        resetIdleTimer(for: key)

        // Serialize operations per WebView instance so concurrent requests never clobber
        // NavigationProxy callbacks or DOM refs mid-action. Storing `opTask` directly ensures
        // `closeSession` cancels the real in-flight operation (not an outer wrapper).
        let previousOp = inst.pendingOp
        let opTask = Task<String, Never> { @MainActor [weak self] in
            if let previousOp { _ = await previousOp.value }
            guard let self, self.instances[key] === inst, !self.clearingScopes.contains(scopeKey) else {
                return Self.errorJSON("closed", message: "Browser tab was closed.", dispatched: false)
            }
            guard self.isForeground, sources.active, sources.phoneBrowserEnabled, valid(), !Task.isCancelled else {
                return Self.errorJSON("phone_backgrounded", message: "Hermie left the foreground.", fallback: "server", dispatched: false)
            }
            if request.action != "request_takeover", self.isFenced(key) {
                return Self.errorJSON(
                    "user_controlling",
                    message: "The user currently has control of the \(Device.name) browser. Call request_takeover to wait for them to finish.",
                    dispatched: false
                )
            }
            let out = await self.executeSerialized(request, on: inst, valid: valid)
            // Never return a completed page payload if this tab was closed or its scope was retired/cleared mid-action.
            // Omit `dispatched: false` here so an already-submitted click/form stays `unconfirmed` and isn't auto-repeated!
            guard self.instances[key] === inst, sources.scopeKey == scopeKey,
                  !self.clearingScopes.contains(scopeKey) else {
                return Self.errorJSON("unconfirmed", message: "Browser tab was closed or cleared during action; verify outcome before repeating.")
            }
            return out
        }
        inst.pendingOp = opTask
        let result = await withTaskCancellationHandler {
            await opTask.value
        } onCancel: {
            opTask.cancel()
        }
        if inst.pendingOp == opTask {
            inst.pendingOp = nil
        }
        guard instances[key] === inst, sources.scopeKey == scopeKey,
              !clearingScopes.contains(scopeKey) else {
            return Self.errorJSON("unconfirmed", message: "Browser tab was closed or cleared during action; verify outcome before repeating.")
        }
        return result
    }

    private func executeSerialized(
        _ request: PhoneBrowserRequest,
        on inst: Instance,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> String {
        let key = inst.key
        updateSession(key) { s in
            s.isBusy = true
            s.lastActivity = Date()
        }
        defer {
            updateSession(key) { s in
                s.isBusy = false
                s.lastActivity = Date()
                if !s.isUserControlling && s.takeoverPrompt == nil {
                    s.statusText = "Ready on \(Device.name)"
                }
            }
        }

        switch request.action {
        case "navigate":
            guard let rawURL = request.url, let url = Self.isAllowedURL(rawURL) else {
                return Self.errorJSON("invalid_url", message: "Only http:// and https:// URLs are allowed.", dispatched: false)
            }
            updateSession(key) { $0.statusText = "Opening \(url.host ?? "page")…" }
            return await performNavigate(inst, url: url, waitMs: request.waitMs, valid: valid)

        case "snapshot":
            updateSession(key) { $0.statusText = "Reading \($0.domain)…" }
            return await performSnapshot(inst, valid: valid)

        case "click":
            guard let ref = request.ref else {
                return Self.errorJSON("invalid_ref", message: "Missing element ref.", dispatched: false)
            }
            updateSession(key) { $0.statusText = "Interacting on \($0.domain)…" }
            return await performClick(inst, ref: ref, waitMs: request.waitMs, valid: valid)

        case "type":
            guard let ref = request.ref, let text = request.text else {
                return Self.errorJSON("invalid_args", message: "Missing ref or text.", dispatched: false)
            }
            updateSession(key) { $0.statusText = "Typing on \($0.domain)…" }
            return await performType(inst, ref: ref, text: text, clear: request.clear, submit: request.submit, waitMs: request.waitMs, valid: valid)

        case "scroll":
            let dir = request.direction ?? "down"
            return await performScroll(inst, direction: dir, valid: valid)

        case "press":
            guard let keyName = request.key else {
                return Self.errorJSON("invalid_key", message: "Missing key.", dispatched: false)
            }
            return await performPress(inst, keyName: keyName, waitMs: request.waitMs, valid: valid)

        case "back":
            updateSession(key) { $0.statusText = "Going back…" }
            return await performBack(inst, waitMs: request.waitMs, valid: valid)

        case "screenshot":
            updateSession(key) { $0.statusText = "Capturing screen…" }
            return await performScreenshot(inst, valid: valid)

        case "request_takeover":
            return await performTakeover(inst, prompt: request.text ?? "", valid: valid)

        default:
            return Self.errorJSON("unsupported_action", message: "Unsupported action: \(request.action)", dispatched: false)
        }
    }

    // MARK: - Instance & Offscreen Container Management

    private func getOrCreateInstance(key: InstanceKey, sources: DeviceConnections) -> Instance {
        if let existing = instances[key] {
            if !existing.isAttachedToSheet && existing.webView.superview == nil {
                attachOffscreen(existing.webView)
            }
            return existing
        }

        // Enforce LRU instance cap to keep iOS memory low.
        if instances.count >= Self.maxLiveInstances,
           let oldest = instances.values
            .filter({ $0.key != presentedKey && activeTakeovers[$0.key] == nil })
            .min(by: { $0.lastUsed < $1.lastUsed }) {
            closeSession(key: oldest.key)
        }

        let storeID = Self.dataStoreIdentifier(scopeKey: key.scopeKey, profile: key.profile)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: storeID)
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.applicationNameForUserAgent = "Version/18.0 Mobile/15E148 Safari/604.1"

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        webView.allowsBackForwardNavigationGestures = true
        let proxy = NavigationProxy()
        webView.navigationDelegate = proxy
        webView.uiDelegate = proxy
        attachOffscreen(webView)

        let inst = Instance(key: key, storeID: storeID, webView: webView, proxy: proxy)
        // Observe live URL, title, HTTPS security, and back-stack directly from WebKit KVO so the
        // sheet header and SPA / #fragment navigations stay authoritative even if a resource hangs.
        inst.observations = [
            webView.observe(\.url, options: [.new]) { [weak self, weak proxy] view, _ in
                Task { @MainActor [weak self, weak proxy] in
                    let raw = view.url?.absoluteString ?? ""
                    self?.updateSession(key) { $0.urlString = raw }
                    proxy?.onURLChange?(raw)
                }
            },
            webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                Task { @MainActor [weak self] in
                    let t = view.title ?? ""
                    self?.updateSession(key) { $0.title = t }
                }
            },
            webView.observe(\.hasOnlySecureContent, options: [.new]) { [weak self] view, _ in
                Task { @MainActor [weak self] in
                    let secure = view.hasOnlySecureContent
                    self?.updateSession(key) { $0.isSecure = secure }
                }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                Task { @MainActor [weak self] in
                    let canBack = view.canGoBack
                    self?.updateSession(key) { $0.canGoBack = canBack }
                }
            },
        ]

        instances[key] = inst
        sources.recordPhoneBrowserProfile(key.profile)
        activeSessions[key] = SessionSummary(
            key: key,
            urlString: "",
            title: "",
            isSecure: false,
            canGoBack: false,
            isBusy: false,
            statusText: "Ready on \(Device.name)",
            takeoverPrompt: nil,
            isUserControlling: false,
            lastActivity: Date()
        )
        return inst
    }

    private func attachOffscreen(_ webView: WKWebView) {
        let host = ensureOffscreenHost()
        webView.removeFromSuperview()
        webView.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        webView.autoresizingMask = []
        host?.addSubview(webView)
    }

    private func ensureOffscreenHost() -> UIView? {
        if let existing = offscreenHost, existing.window != nil {
            return existing
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.first(where: { $0.activationState == .foregroundActive })?.windows.first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
        guard let window else { return nil }
        let host = UIView(frame: CGRect(x: -10_000, y: -10_000, width: 390, height: 844))
        host.isUserInteractionEnabled = false
        host.accessibilityElementsHidden = true
        host.alpha = 0.01
        window.addSubview(host)
        offscreenHost = host
        return host
    }

    private func resetIdleTimer(for key: InstanceKey) {
        guard let inst = instances[key] else { return }
        inst.idleTask?.cancel()
        inst.idleTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: Self.idleTimeout)
            } catch {
                return
            }
            guard let self,
                  self.presentedKey != key,
                  self.activeTakeovers[key] == nil,
                  self.activeSessions[key]?.isBusy != true else {
                return
            }
            self.closeSession(key: key)
        }
    }

    private func cancelAllTakeovers(reason: String, clearControlIfSheetHidden: Bool) {
        let existing = activeTakeovers
        activeTakeovers.removeAll()
        for (key, takeover) in existing {
            updateSession(key) { s in
                s.takeoverPrompt = nil
                if clearControlIfSheetHidden && presentedKey != key {
                    s.isUserControlling = false
                }
            }
            takeover.continuation.resume(returning: .interrupted(reason: reason))
        }
    }

    // MARK: - Actions

    private func performNavigate(
        _ inst: Instance,
        url: URL,
        waitMs: Int?,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> String {
        let initialURL = inst.webView.url?.absoluteString ?? ""
        let outcome = await awaitNavigation(key: inst.key, initialURL: initialURL, action: .load(url), valid: valid)
        switch outcome {
        case .failed(let errJSON):
            return errJSON
        case .finished(let stillLoading):
            await settleWait(waitMs ?? 350, valid: valid)
            guard isForeground, valid(), !Task.isCancelled else {
                return Self.errorJSON("phone_backgrounded", message: "App left foreground during navigation.", fallback: "server")
            }
            let finalURL = inst.webView.url?.absoluteString ?? url.absoluteString
            let title = inst.webView.title ?? ""
            var payload: [String: Any] = [
                "ok": true,
                "url": finalURL,
                "title": title,
            ]
            if stillLoading { payload["still_loading"] = true }
            return Self.encodeJSON(payload)
        }
    }

    private func performBack(
        _ inst: Instance,
        waitMs: Int?,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> String {
        guard inst.webView.canGoBack else {
            return Self.encodeJSON([
                "ok": true,
                "went_back": false,
                "url": inst.webView.url?.absoluteString ?? "",
                "title": inst.webView.title ?? "",
            ])
        }
        let initialURL = inst.webView.url?.absoluteString ?? ""
        let outcome = await awaitNavigation(key: inst.key, initialURL: initialURL, action: .goBack, valid: valid)
        switch outcome {
        case .failed(let errJSON):
            return errJSON
        case .finished(let stillLoading):
            await settleWait(waitMs ?? 300, valid: valid)
            guard isForeground, valid(), !Task.isCancelled else {
                return Self.errorJSON("phone_backgrounded", message: "App left foreground during back navigation.", fallback: "server")
            }
            let finalURL = inst.webView.url?.absoluteString ?? ""
            let title = inst.webView.title ?? ""
            var payload: [String: Any] = [
                "ok": true,
                "went_back": true,
                "url": finalURL,
                "title": title,
            ]
            if stillLoading { payload["still_loading"] = true }
            return Self.encodeJSON(payload)
        }
    }

    private func performSnapshot(
        _ inst: Instance,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> String {
        guard isForeground, valid(), !Task.isCancelled else {
            return Self.errorJSON("phone_backgrounded", message: "App is not active.", fallback: "server")
        }
        do {
            // Run strictly in `.defaultClient` (isolated from page JS!) so pages cannot override JSON.stringify.
            let raw = try await inst.webView.callAsyncJavaScript(
                Self.snapshotScript,
                arguments: [:],
                in: nil,
                contentWorld: .defaultClient
            )
            guard var dict = raw as? [String: Any] else {
                return Self.errorJSON("snapshot_failed", message: "Could not serialize page snapshot.")
            }
            // Overwrite URL and title authoritatively from WebKit native state (never trust page JS).
            dict["ok"] = true
            dict["url"] = inst.webView.url?.absoluteString ?? ""
            dict["title"] = inst.webView.title ?? ""
            dict.removeValue(forKey: "warning")
            return Self.encodeJSON(dict)
        } catch {
            return Self.errorJSON("snapshot_failed", message: error.localizedDescription)
        }
    }

    private func performClick(
        _ inst: Instance,
        ref: String,
        waitMs: Int?,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> String {
        let normalized = ref.hasPrefix("@") ? String(ref.dropFirst()) : ref
        do {
            let result = try await inst.webView.callAsyncJavaScript(
                Self.clickScript,
                arguments: ["ref": normalized],
                in: nil,
                contentWorld: .defaultClient
            )
            await settleWait(waitMs ?? 450, valid: valid)
            if inst.webView.isLoading {
                _ = await waitUntilNotLoading(inst, valid: valid)
            }
            guard isForeground, valid(), !Task.isCancelled else {
                return Self.errorJSON("unconfirmed", message: "App left foreground after click; verify outcome before repeating.")
            }
            let dict = result as? [String: Any] ?? [:]
            if dict["ok"] as? Bool != true {
                return Self.errorJSON("element_not_found", message: dict["error"] as? String ?? "Element \(ref) not found. Take a fresh snapshot.", dispatched: false)
            }
            return Self.encodeJSON([
                "ok": true,
                "clicked": "@\(normalized)",
                "url": inst.webView.url?.absoluteString ?? "",
                "title": inst.webView.title ?? "",
            ])
        } catch {
            return Self.errorJSON("click_failed", message: error.localizedDescription)
        }
    }

    private func performType(
        _ inst: Instance,
        ref: String,
        text: String,
        clear: Bool,
        submit: Bool,
        waitMs: Int?,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> String {
        let normalized = ref.hasPrefix("@") ? String(ref.dropFirst()) : ref
        do {
            let result = try await inst.webView.callAsyncJavaScript(
                Self.typeScript,
                arguments: [
                    "ref": normalized,
                    "text": text,
                    "clear": clear,
                    "submit": submit,
                ],
                in: nil,
                contentWorld: .defaultClient
            )
            await settleWait(waitMs ?? (submit ? 500 : 150), valid: valid)
            if submit && inst.webView.isLoading {
                _ = await waitUntilNotLoading(inst, valid: valid)
            }
            guard isForeground, valid(), !Task.isCancelled else {
                return Self.errorJSON("unconfirmed", message: "App left foreground after typing; verify outcome before repeating.")
            }
            let dict = result as? [String: Any] ?? [:]
            if dict["ok"] as? Bool != true {
                return Self.errorJSON("element_not_found", message: dict["error"] as? String ?? "Element \(ref) not found. Take a fresh snapshot.", dispatched: false)
            }
            return Self.encodeJSON([
                "ok": true,
                "typed": "@\(normalized)",
                "submitted": submit,
                "url": inst.webView.url?.absoluteString ?? "",
                "title": inst.webView.title ?? "",
            ])
        } catch {
            return Self.errorJSON("type_failed", message: error.localizedDescription)
        }
    }

    private func performScroll(
        _ inst: Instance,
        direction: String,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> String {
        do {
            let result = try await inst.webView.callAsyncJavaScript(
                Self.scrollScript,
                arguments: ["direction": direction],
                in: nil,
                contentWorld: .defaultClient
            )
            guard isForeground, valid(), !Task.isCancelled else {
                return Self.errorJSON("phone_backgrounded", message: "App left foreground.", fallback: "server")
            }
            let dict = result as? [String: Any] ?? [:]
            return Self.encodeJSON([
                "ok": true,
                "direction": direction,
                "scrollY": dict["scrollY"] as? Int ?? 0,
                "scrollHeight": dict["scrollHeight"] as? Int ?? 0,
                "viewportHeight": dict["viewportHeight"] as? Int ?? 0,
            ])
        } catch {
            return Self.errorJSON("scroll_failed", message: error.localizedDescription)
        }
    }

    private func performPress(
        _ inst: Instance,
        keyName: String,
        waitMs: Int?,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> String {
        do {
            let result = try await inst.webView.callAsyncJavaScript(
                Self.pressScript,
                arguments: ["key": keyName],
                in: nil,
                contentWorld: .defaultClient
            )
            let dict = result as? [String: Any] ?? [:]
            if dict["ok"] as? Bool == false {
                return Self.errorJSON("unsupported_key", message: dict["error"] as? String ?? "Unsupported key.")
            }
            await settleWait(waitMs ?? 300, valid: valid)
            if inst.webView.isLoading {
                _ = await waitUntilNotLoading(inst, valid: valid)
            }
            return Self.encodeJSON([
                "ok": true,
                "key": keyName,
                "url": inst.webView.url?.absoluteString ?? "",
                "title": inst.webView.title ?? "",
            ])
        } catch {
            return Self.errorJSON("press_failed", message: error.localizedDescription)
        }
    }

    private func performScreenshot(
        _ inst: Instance,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> String {
        guard isForeground, valid(), !Task.isCancelled else {
            return Self.errorJSON("phone_backgrounded", message: "App left foreground.", fallback: "server", dispatched: false)
        }
        guard !isFenced(inst.key) else {
            return Self.errorJSON("user_controlling", message: "Screenshots are paused while the user is in control.", dispatched: false)
        }
        // Fail closed: mask sensitive fields across the main document, shadow roots, and same-origin
        // child frames, AND hide inaccessible cross-origin iframes during capture. If masking throws
        // or cannot confirm coverage, withhold the screenshot completely.
        do {
            let masked = try await inst.webView.callAsyncJavaScript(
                Self.maskSensitiveInputsScript,
                arguments: ["mask": true],
                in: nil,
                contentWorld: .defaultClient
            )
            guard masked as? Bool == true else {
                _ = try? await inst.webView.callAsyncJavaScript(Self.maskSensitiveInputsScript, arguments: ["mask": false], in: nil, contentWorld: .defaultClient)
                return Self.errorJSON("screenshot_redaction_failed", message: "Could not verify sensitive-field masking before capture.", dispatched: false)
            }
        } catch {
            _ = try? await inst.webView.callAsyncJavaScript(Self.maskSensitiveInputsScript, arguments: ["mask": false], in: nil, contentWorld: .defaultClient)
            return Self.errorJSON("screenshot_redaction_failed", message: "Could not verify sensitive-field masking before capture.", dispatched: false)
        }

        // Recheck live instance + scope ownership before taking pixels.
        guard instances[inst.key] === inst, !clearingScopes.contains(inst.key.scopeKey), !Task.isCancelled else {
            _ = try? await inst.webView.callAsyncJavaScript(Self.maskSensitiveInputsScript, arguments: ["mask": false], in: nil, contentWorld: .defaultClient)
            return Self.errorJSON("closed", message: "Browser tab was closed or cleared before capture.", dispatched: false)
        }

        let config = WKSnapshotConfiguration()
        config.snapshotWidth = NSNumber(value: 390)
        let captured: Result<UIImage, Error>
        do {
            let image = try await inst.webView.takeSnapshot(configuration: config)
            captured = .success(image)
        } catch {
            captured = .failure(error)
        }

        // Always restore masked inputs and frames synchronously before returning.
        _ = try? await inst.webView.callAsyncJavaScript(
            Self.maskSensitiveInputsScript,
            arguments: ["mask": false],
            in: nil,
            contentWorld: .defaultClient
        )

        switch captured {
        case .failure(let error):
            return Self.errorJSON("screenshot_failed", message: error.localizedDescription)
        case .success(let image):
            // Recheck Take Control fence AND tab/scope ownership AFTER capture so a user opening the sheet
            // or tapping Clear Browser Data mid-capture can never leak a frame!
            guard isForeground, valid(), !Task.isCancelled, !isFenced(inst.key),
                  instances[inst.key] === inst, !clearingScopes.contains(inst.key.scopeKey) else {
                return Self.errorJSON("user_controlling", message: "Screenshot discarded because user took control, tab closed, or data was cleared.", dispatched: false)
            }
            let resized = Self.resizeForUpload(image, maxPixelWidth: 780)
            guard let jpeg = resized.jpegData(compressionQuality: 0.6) else {
                return Self.errorJSON("screenshot_failed", message: "Could not encode screenshot JPEG.")
            }
            return Self.encodeJSON([
                "ok": true,
                "url": inst.webView.url?.absoluteString ?? "",
                "title": inst.webView.title ?? "",
                "width": Int(resized.size.width * resized.scale),
                "height": Int(resized.size.height * resized.scale),
                "image_base64": jpeg.base64EncodedString(),
            ])
        }
    }

    private func performTakeover(
        _ inst: Instance,
        prompt: String,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> String {
        let key = inst.key
        // Never swap another chat's page into an already-open Take Control sheet while the user
        // may be typing credentials or signing in on another tab.
        if let activeSheet = presentedKey, activeSheet != key {
            return Self.errorJSON(
                "user_busy",
                message: "The user is currently interacting with another browser tab on this \(Device.name). Wait until they finish and retry.",
                dispatched: false
            )
        }
        let myToken = UUID()
        if let old = activeTakeovers.removeValue(forKey: key) {
            old.continuation.resume(returning: .cancelled)
        }
        let cleanPrompt = prompt.isEmpty ? "Complete sign-in or verification, then tap Done." : prompt
        updateSession(key) { s in
            s.takeoverPrompt = cleanPrompt
            s.isUserControlling = true
            s.statusText = cleanPrompt
        }
        presentedKey = key

        let outcome: TakeoverOutcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if !self.isForeground || !valid() || Task.isCancelled {
                    continuation.resume(returning: .interrupted(reason: "phone_backgrounded"))
                    return
                }
                self.activeTakeovers[key] = ActiveTakeover(token: myToken, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.activeTakeovers[key]?.token == myToken,
                      let mine = self.activeTakeovers.removeValue(forKey: key) else { return }
                mine.continuation.resume(returning: .interrupted(reason: "cancelled"))
            }
        }

        // Only clear prompt/control if NO newer takeover replaced ours; and NEVER drop `isUserControlling`
        // while the user still has the sheet visibly open on screen!
        if activeTakeovers[key] == nil {
            updateSession(key) { s in
                s.takeoverPrompt = nil
                if presentedKey != key {
                    s.isUserControlling = false
                }
            }
        }

        switch outcome {
        case .handedBack:
            return Self.encodeJSON([
                "ok": true,
                "handed_back": true,
                "url": inst.webView.url?.absoluteString ?? "",
                "title": inst.webView.title ?? "",
            ])
        case .cancelled:
            return Self.encodeJSON([
                "ok": false,
                "error": "takeover_cancelled",
                "message": "The user dismissed the browser without tapping Done.",
            ])
        case .interrupted(let reason):
            return Self.errorJSON(reason, message: "Takeover interrupted (\(reason)).", fallback: "server")
        }
    }

    // MARK: - Navigation & Wait Helpers

    private enum NavigationOutcome {
        case finished(stillLoading: Bool)
        case failed(String)
    }

    private enum NavAction: Sendable {
        case load(URL)
        case goBack
    }

    private func awaitNavigation(
        key: InstanceKey,
        initialURL: String,
        action: NavAction,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> NavigationOutcome {
        let navID = UUID()

        let rawOutcome: Result<Bool, Error> = await withTaskCancellationHandler {
            await self.startNavigation(key: key, navID: navID, initialURL: initialURL, action: action, valid: valid)
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let inst = self.instances[key], inst.proxy.activeNavID == navID else { return }
                inst.webView.stopLoading()
                inst.proxy.onAbort?(navID)
            }
        }

        guard isForeground, valid(), !Task.isCancelled else {
            return .failed(Self.errorJSON("phone_backgrounded", message: "App left foreground during load.", fallback: "server"))
        }
        switch rawOutcome {
        case .success(let stillLoading):
            return .finished(stillLoading: stillLoading)
        case .failure(let error):
            return .failed(Self.errorJSON("navigation_failed", message: error.localizedDescription))
        }
    }

    private func startNavigation(
        key: InstanceKey,
        navID: UUID,
        initialURL: String,
        action: NavAction,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> Result<Bool, Error> {
        guard let inst = instances[key] else {
            return .failure(URLError(.cancelled))
        }
        inst.proxy.activeNavID = navID
        inst.proxy.didCommitActiveNav = false

        return await withCheckedContinuation { continuation in
            var resumed = false
            func finish(_ result: Result<Bool, Error>) {
                guard !resumed else { return }
                resumed = true
                if inst.proxy.activeNavID == navID {
                    inst.proxy.activeNavID = nil
                    inst.proxy.onCommit = nil
                    inst.proxy.onFinish = nil
                    inst.proxy.onFail = nil
                    inst.proxy.onAbort = nil
                    inst.proxy.onURLChange = nil
                }
                continuation.resume(returning: result)
            }

            let timeoutTask = Task { @MainActor in
                try? await Task.sleep(for: Self.navigationTimeout)
                // If the document already committed and only a slow subresource hung, succeed with `still_loading: true`!
                if inst.proxy.activeNavID == navID && inst.proxy.didCommitActiveNav {
                    finish(.success(true))
                } else {
                    finish(.failure(URLError(.timedOut)))
                }
            }

            inst.proxy.onFinish = { id in
                guard id == navID else { return }
                timeoutTask.cancel()
                finish(.success(false))
            }
            inst.proxy.onAbort = { id in
                guard id == navID else { return }
                timeoutTask.cancel()
                finish(.failure(URLError(.cancelled)))
            }
            inst.proxy.onFail = { [weak self] id, error in
                guard id == navID else { return }
                let ns = error as NSError
                if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled,
                   self?.isForeground == true, valid(), !Task.isCancelled {
                    return
                }
                timeoutTask.cancel()
                finish(.failure(error))
            }
            // Resolve same-document #fragment and SPA history.back() changes immediately when URL changes
            // without an active full-document load!
            inst.proxy.onURLChange = { [weak inst] newURL in
                guard let inst, inst.proxy.activeNavID == navID,
                      !newURL.isEmpty, newURL != initialURL, !inst.webView.isLoading else { return }
                timeoutTask.cancel()
                finish(.success(false))
            }
            switch action {
            case .load(let url):
                inst.webView.load(URLRequest(url: url, timeoutInterval: 20))
            case .goBack:
                inst.webView.goBack()
            }
            // Also handle instantaneous same-document navigation (e.g. fragment change that completes synchronously).
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                guard !resumed, inst.proxy.activeNavID == navID, !inst.webView.isLoading else { return }
                let current = inst.webView.url?.absoluteString ?? ""
                let isSameFragment: Bool
                if case .load(let target) = action, target.fragment != nil, current == target.absoluteString {
                    isSameFragment = true
                } else {
                    isSameFragment = false
                }
                if !current.isEmpty && (current != initialURL || inst.proxy.didCommitActiveNav || isSameFragment) {
                    timeoutTask.cancel()
                    finish(.success(false))
                }
            }
        }
    }

    private func waitUntilNotLoading(
        _ inst: Instance,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(12)
        while inst.webView.isLoading && ContinuousClock.now < deadline {
            guard isForeground, valid(), !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(120))
        }
        return !inst.webView.isLoading
    }

    private func settleWait(_ ms: Int, valid: @escaping @MainActor @Sendable () -> Bool) async {
        let clamped = min(max(ms, 0), 10_000)
        guard clamped > 0 else { return }
        let deadline = ContinuousClock.now + .milliseconds(clamped)
        while ContinuousClock.now < deadline {
            guard isForeground, valid(), !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private nonisolated static func resizeForUpload(_ image: UIImage, maxPixelWidth: CGFloat) -> UIImage {
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        guard pixelWidth > maxPixelWidth, pixelWidth > 0 else { return image }
        let ratio = maxPixelWidth / pixelWidth
        let target = CGSize(width: floor(pixelWidth * ratio), height: floor(pixelHeight * ratio))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    private nonisolated static func encodeJSON(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"error":"encoding_failed"}"#
        }
        return text
    }

    private nonisolated static func errorJSON(
        _ code: String,
        message: String,
        fallback: String? = nil,
        dispatched: Bool? = nil
    ) -> String {
        var obj: [String: Any] = ["ok": false, "error": code, "message": message]
        if let fallback { obj["fallback"] = fallback }
        if let dispatched { obj["dispatched"] = dispatched }
        return encodeJSON(obj)
    }

    // MARK: - Embedded DOM Automation Scripts (executed in isolated WKContentWorld.defaultClient)

    private static let sensitiveHelperJS = #"""
      const isSensitive = (el) => {
        const type = (el.getAttribute('type') || '').toLowerCase();
        if (type === 'password') return true;
        const ac = (el.getAttribute('autocomplete') || '').toLowerCase();
        if (ac.includes('password') || ac.includes('cc-') || ac.includes('one-time-code')) return true;
        const raw = [
          el.getAttribute('name') || '',
          el.getAttribute('id') || '',
          el.getAttribute('aria-label') || '',
          el.getAttribute('placeholder') || ''
        ].join(' ');
        const split = raw.replace(/([a-z])([A-Z])/g, '$1 $2').toLowerCase();
        const tokens = split.split(/[^a-z0-9]+/).filter(Boolean);
        const sensitiveTokens = new Set([
          'password', 'passwd', 'pwd', 'passcode', 'pin', 'ssn',
          'cvv', 'cvv2', 'cvc', 'cvc2', 'csc', 'cid',
          'ccnum', 'ccnumber', 'cardnumber', 'pan',
          'otp', 'totp', 'mfa', '2fa'
        ]);
        if (tokens.some(t => sensitiveTokens.has(t))) return true;
        const joined = tokens.join(' ');
        return /\b(card number|credit card|debit card|security code|verification code|one time code|pass code)\b/.test(joined);
      };
    """#

    private static let snapshotScript = #"""
      const MAX_ELEMENTS = 400;
      const MAX_TEXT = 16000;
    """# + sensitiveHelperJS + #"""
      const visibleRect = (el) => {
        const style = window.getComputedStyle(el);
        if (!style || style.display === 'none' || style.visibility === 'hidden' || parseFloat(style.opacity || '1') === 0) return null;
        const rect = el.getBoundingClientRect();
        return (rect.width > 0 && rect.height > 0) ? rect : null;
      };
      const clean = (s, max = 140) => (s || '').replace(/\s+/g, ' ').trim().slice(0, max);
      const selector = 'a[href], button, input:not([type="hidden"]), textarea, select, [role="button"], [role="link"], [role="textbox"], [role="checkbox"], [role="radio"], [role="combobox"], [role="tab"], [role="menuitem"], [contenteditable="true"]';

      const prev = document.querySelectorAll('[data-hermie-ref]');
      prev.forEach(el => el.removeAttribute('data-hermie-ref'));

      const vw = Math.max(window.innerWidth || document.documentElement.clientWidth || 390, 1);
      const vh = Math.max(window.innerHeight || document.documentElement.clientHeight || 844, 1);
      const candidates = Array.from(document.querySelectorAll(selector));
      const inView = [];
      const nearView = [];
      const offscreen = [];
      let totalVisible = 0;

      for (let order = 0; order < candidates.length; order++) {
        const el = candidates[order];
        const rect = visibleRect(el);
        if (!rect) continue;
        totalVisible += 1;
        const item = { el, order };
        if (rect.bottom >= 0 && rect.top <= vh && rect.right >= 0 && rect.left <= vw) {
          inView.push(item);
        } else if (rect.bottom >= -vh && rect.top <= vh * 2) {
          nearView.push(item);
        } else {
          offscreen.push(item);
        }
      }

      // Prioritize controls inside the current viewport (then nearby, then remaining DOM) so
      // scrolling down on navigation-heavy pages always exposes on-screen controls.
      let chosen;
      if (totalVisible <= MAX_ELEMENTS) {
        chosen = inView.concat(nearView, offscreen);
      } else {
        chosen = [];
        for (const bucket of [inView, nearView, offscreen]) {
          for (const item of bucket) {
            if (chosen.length >= MAX_ELEMENTS) break;
            chosen.push(item);
          }
          if (chosen.length >= MAX_ELEMENTS) break;
        }
      }
      chosen.sort((a, b) => a.order - b.order);

      const elements = [];
      let idx = 0;
      for (const { el } of chosen) {
        idx += 1;
        const ref = 'e' + idx;
        el.setAttribute('data-hermie-ref', ref);
        const tag = el.tagName.toLowerCase();
        const role = el.getAttribute('role') || (tag === 'a' ? 'link' : tag === 'button' ? 'button' : (el.getAttribute('type') || tag));
        const label = clean(el.getAttribute('aria-label') || el.innerText || el.textContent || el.getAttribute('title') || el.getAttribute('placeholder') || el.getAttribute('name') || '');
        const entry = { ref: '@' + ref, tag, role, text: label };
        if (tag === 'input' || tag === 'textarea' || tag === 'select') {
          if (isSensitive(el)) {
            entry.value = el.value ? '[redacted]' : '';
          } else {
            entry.value = clean(el.value || '', 120);
          }
          const ph = clean(el.getAttribute('placeholder') || '', 80);
          if (ph) entry.placeholder = ph;
          if (el.type === 'checkbox' || el.type === 'radio') entry.checked = !!el.checked;
        }
        if (tag === 'a' && el.href && (el.href.startsWith('http://') || el.href.startsWith('https://'))) {
          entry.href = el.href.slice(0, 240);
        }
        if (el.disabled || el.getAttribute('aria-disabled') === 'true') entry.disabled = true;
        elements.push(entry);
      }

      const rawText = (document.body ? document.body.innerText : '') || '';
      const fullText = rawText.replace(/\n{3,}/g, '\n\n').trim();
      const totalTextLength = fullText.length;
      const scrollY = Math.round(window.scrollY || 0);
      const scrollHeight = Math.round(document.documentElement.scrollHeight || 0);
      let text = fullText;
      let textTruncated = false;

      if (totalTextLength > MAX_TEXT) {
        textTruncated = true;
        if (scrollY <= 0 || !document.body) {
          text = fullText.slice(0, MAX_TEXT);
        } else {
          const skipTags = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'SVG']);
          const visCache = new WeakMap();
          const isParentVisible = (parent) => {
            if (!parent || parent.nodeType !== 1) return false;
            if (visCache.has(parent)) return visCache.get(parent);
            let cur = parent;
            let ok = true;
            while (cur && cur.nodeType === 1) {
              if (skipTags.has(cur.tagName)) { ok = false; break; }
              const st = window.getComputedStyle(cur);
              if (st && (st.display === 'none' || st.visibility === 'hidden' || parseFloat(st.opacity || '1') === 0)) {
                ok = false;
                break;
              }
              cur = cur.parentElement;
            }
            visCache.set(parent, ok);
            return ok;
          };

          const beforeParts = [];
          const afterParts = [];
          let afterLen = 0;
          let started = false;
          const range = document.createRange();
          const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
          let node;
          while ((node = walker.nextNode())) {
            const chunk = (node.nodeValue || '').replace(/\s+/g, ' ').trim();
            if (!chunk) continue;
            if (!isParentVisible(node.parentElement)) continue;
            if (!started) {
              let rect = null;
              try {
                range.selectNodeContents(node);
                rect = range.getBoundingClientRect();
              } catch (_) {}
              if (!rect || (rect.width === 0 && rect.height === 0)) continue;
              if (rect.bottom >= 0) {
                started = true;
                let piece = chunk;
                if (rect.top < 0 && rect.height > vh && piece.length > MAX_TEXT) {
                  const frac = Math.min(0.95, Math.max(0, -rect.top / Math.max(rect.height, 1)));
                  piece = piece.slice(Math.floor(piece.length * frac));
                }
                afterParts.push(piece);
                afterLen += piece.length + 1;
              } else {
                beforeParts.push(chunk);
              }
            } else {
              afterParts.push(chunk);
              afterLen += chunk.length + 1;
              if (afterLen >= MAX_TEXT) break;
            }
          }

          let combined = afterParts.join('\n').trim();
          if (combined.length > 0 && combined.length < MAX_TEXT && beforeParts.length > 0) {
            const need = MAX_TEXT - combined.length - 1;
            if (need > 0) {
              const prefix = beforeParts.join('\n');
              const tail = prefix.length > need ? prefix.slice(prefix.length - need).trimStart() : prefix;
              if (tail) combined = tail + '\n' + combined;
            }
          }
          if (combined.length > 0) {
            text = combined.slice(0, MAX_TEXT);
          } else {
            const maxScroll = Math.max(1, scrollHeight - vh);
            const ratio = Math.min(1, Math.max(0, scrollY / maxScroll));
            const start = Math.floor(Math.max(0, totalTextLength - MAX_TEXT) * ratio);
            text = fullText.slice(start, start + MAX_TEXT);
          }
        }
      }

      return {
        readyState: document.readyState,
        scrollY,
        scrollHeight,
        viewportHeight: Math.round(window.innerHeight || 0),
        totalElements: totalVisible,
        truncated: totalVisible > elements.length,
        totalTextLength,
        textTruncated,
        elements,
        text
      };
    """#

    private static let maskSensitiveInputsScript = sensitiveHelperJS + #"""
      const saveAndSet = (el, props, marker) => {
        if (!el.hasAttribute(marker)) {
          const hadStyle = el.hasAttribute('style');
          el.setAttribute(marker, hadStyle ? '1' : '0');
          if (hadStyle) el.setAttribute(marker + '-style', el.getAttribute('style') || '');
        }
        // Always disable CSS transitions and animations FIRST and force style commit so hiding
        // takes effect immediately before `takeSnapshot` runs (never mid-transition!).
        el.style.setProperty('transition', 'none', 'important');
        el.style.setProperty('animation', 'none', 'important');
        void el.offsetWidth;
        for (const [prop, val] of props) {
          el.style.setProperty(prop, val, 'important');
        }
      };

      const restoreProps = (el, marker) => {
        if (!el.hasAttribute(marker)) return;
        const hadStyle = el.getAttribute(marker) === '1';
        if (hadStyle) {
          el.setAttribute('style', el.getAttribute(marker + '-style') || '');
          el.removeAttribute(marker + '-style');
        } else {
          el.removeAttribute('style');
        }
        el.removeAttribute(marker);
      };

      const maskElement = (el) => {
        if (mask) {
          saveAndSet(el, [
            ['-webkit-text-security', 'disc'],
            ['color', 'transparent']
          ], 'data-hermie-prev-sec');
        } else {
          restoreProps(el, 'data-hermie-prev-sec');
        }
      };

      const maskOpaqueFrame = (frame) => {
        if (mask) {
          saveAndSet(frame, [
            ['visibility', 'hidden'],
            ['opacity', '0']
          ], 'data-hermie-prev-vis');
        } else {
          restoreProps(frame, 'data-hermie-prev-vis');
        }
      };

      const touchedDocs = [];
      const walkRoot = (root, depth) => {
        if (!root) return true;
        if (depth > 8) return !mask;
        if (root.nodeType === 9) touchedDocs.push(root);
        const inputs = root.querySelectorAll ? Array.from(root.querySelectorAll('input, textarea')) : [];
        for (const el of inputs) {
          if (isSensitive(el) || (!mask && el.hasAttribute('data-hermie-prev-sec'))) {
            maskElement(el);
          }
        }
        const all = root.querySelectorAll ? Array.from(root.querySelectorAll('*')) : [];
        for (const node of all) {
          if (node.shadowRoot) {
            if (!walkRoot(node.shadowRoot, depth + 1)) return false;
          }
        }
        const frames = root.querySelectorAll ? Array.from(root.querySelectorAll('iframe, frame')) : [];
        for (const frame of frames) {
          let childDoc = null;
          try {
            childDoc = frame.contentDocument;
          } catch (_) {
            childDoc = null;
          }
          if (childDoc && childDoc.documentElement) {
            // Same-origin frame: recursively inspect and mask sensitive inputs inside it.
            if (!walkRoot(childDoc, depth + 1)) return false;
            if (!mask && frame.hasAttribute('data-hermie-prev-vis')) {
              maskOpaqueFrame(frame);
            }
          } else {
            // Cross-origin or inaccessible frame (e.g. Stripe/Adyen/3DS payment embed):
            // cannot inspect its DOM, so hide its pixels during capture and restore immediately after.
            maskOpaqueFrame(frame);
          }
        }
        return true;
      };

      const ok = walkRoot(document, 0);
      // Force final layout flush across every touched document before returning to `takeSnapshot`.
      for (const d of touchedDocs) {
        if (d.documentElement) { void d.documentElement.offsetHeight; }
      }
      return ok;
    """#

    private static let clickScript = #"""
      const el = document.querySelector('[data-hermie-ref="' + ref + '"]');
      if (!el) return { ok: false, error: 'Element @' + ref + ' not found. Call snapshot first.' };
      el.scrollIntoView({ behavior: 'instant', block: 'center', inline: 'center' });
      try { el.focus({ preventScroll: true }); } catch (_) {}
      for (const type of ['pointerdown', 'mousedown', 'pointerup', 'mouseup']) {
        try {
          el.dispatchEvent(new MouseEvent(type, { bubbles: true, cancelable: true, view: window }));
        } catch (_) {}
      }
      if (typeof el.click === 'function') {
        try { el.click(); } catch (_) {}
      } else {
        try {
          el.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, view: window }));
        } catch (_) {}
      }
      return { ok: true };
    """#

    private static let typeScript = #"""
      const el = document.querySelector('[data-hermie-ref="' + ref + '"]');
      if (!el) return { ok: false, error: 'Element @' + ref + ' not found. Call snapshot first.' };
      el.scrollIntoView({ behavior: 'instant', block: 'center', inline: 'center' });
      try { el.focus({ preventScroll: true }); } catch (_) {}
      const tag = el.tagName.toLowerCase();
      if (tag === 'select') {
        const opt = Array.from(el.options || []).find(o => o.value === text || (o.textContent || '').trim().toLowerCase() === text.trim().toLowerCase());
        if (opt) {
          el.value = opt.value;
          el.dispatchEvent(new Event('input', { bubbles: true }));
          el.dispatchEvent(new Event('change', { bubbles: true }));
          return { ok: true };
        }
        return { ok: false, error: 'No matching option for "' + text + '".' };
      }
      if (el.isContentEditable) {
        el.textContent = clear ? text : ((el.textContent || '') + text);
        el.dispatchEvent(new Event('input', { bubbles: true }));
      } else {
        const proto = tag === 'textarea' ? window.HTMLTextAreaElement.prototype : window.HTMLInputElement.prototype;
        const setter = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
        const nextValue = clear ? text : ((el.value || '') + text);
        if (setter) setter.call(el, nextValue);
        else el.value = nextValue;
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
      }
      if (submit) {
        const ev = new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true, cancelable: true });
        const notPrevented = el.dispatchEvent(ev);
        el.dispatchEvent(new KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true }));
        if (notPrevented && tag !== 'textarea') {
          const form = el.form || (el.closest && el.closest('form'));
          if (form) {
            if (typeof form.requestSubmit === 'function') form.requestSubmit();
            else form.submit();
          }
        }
      }
      return { ok: true };
    """#

    private static let scrollScript = #"""
      const vh = Math.max(window.innerHeight || 800, 300);
      if (direction === 'top') window.scrollTo({ top: 0, behavior: 'instant' });
      else if (direction === 'bottom') window.scrollTo({ top: document.documentElement.scrollHeight, behavior: 'instant' });
      else if (direction === 'up') window.scrollBy({ top: -Math.round(vh * 0.75), behavior: 'instant' });
      else window.scrollBy({ top: Math.round(vh * 0.75), behavior: 'instant' });
      return {
        ok: true,
        scrollY: Math.round(window.scrollY || 0),
        scrollHeight: Math.round(document.documentElement.scrollHeight || 0),
        viewportHeight: Math.round(window.innerHeight || 0)
      };
    """#

    private static let pressScript = #"""
      const keyMap = {
        Enter: { eventKey: 'Enter', code: 'Enter', keyCode: 13 },
        Tab: { eventKey: 'Tab', code: 'Tab', keyCode: 9 },
        Escape: { eventKey: 'Escape', code: 'Escape', keyCode: 27 },
        Backspace: { eventKey: 'Backspace', code: 'Backspace', keyCode: 8 },
        Space: { eventKey: ' ', code: 'Space', keyCode: 32 },
        ArrowUp: { eventKey: 'ArrowUp', code: 'ArrowUp', keyCode: 38 },
        ArrowDown: { eventKey: 'ArrowDown', code: 'ArrowDown', keyCode: 40 }
      };
      const meta = keyMap[key];
      if (!meta) return { ok: false, error: 'Unsupported key: ' + key };

      const el = document.activeElement || document.body;
      const tag = el && el.tagName ? el.tagName.toLowerCase() : '';
      const role = el && el.getAttribute ? (el.getAttribute('role') || '').toLowerCase() : '';

      const setNativeValue = (node, nextVal) => {
        const proto = node.tagName.toLowerCase() === 'textarea'
          ? window.HTMLTextAreaElement.prototype
          : window.HTMLInputElement.prototype;
        const setter = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
        if (setter) setter.call(node, nextVal);
        else node.value = nextVal;
        node.dispatchEvent(new Event('input', { bubbles: true }));
      };

      const ev = new KeyboardEvent('keydown', {
        key: meta.eventKey,
        code: meta.code,
        keyCode: meta.keyCode,
        which: meta.keyCode,
        bubbles: true,
        cancelable: true
      });
      const notPrevented = el.dispatchEvent(ev);

      if (notPrevented) {
        if (key === 'Enter') {
          if (tag === 'button' || tag === 'a' || role === 'button' || role === 'link') {
            if (typeof el.click === 'function') el.click();
          } else if (tag !== 'textarea' && el && (el.form || (el.closest && el.closest('form')))) {
            const form = el.form || el.closest('form');
            if (typeof form.requestSubmit === 'function') form.requestSubmit();
            else form.submit();
          }
        } else if (key === 'Tab') {
          const tabSel = 'a[href], button:not([disabled]), input:not([type="hidden"]):not([disabled]), textarea:not([disabled]), select:not([disabled]), [tabindex]:not([tabindex="-1"]), [contenteditable="true"]';
          const tabbables = Array.from(document.querySelectorAll(tabSel)).filter(node => {
            if (node.disabled || node.tabIndex < 0) return false;
            const style = window.getComputedStyle(node);
            if (!style || style.display === 'none' || style.visibility === 'hidden') return false;
            const rect = node.getBoundingClientRect();
            return rect.width > 0 && rect.height > 0;
          });
          if (tabbables.length > 0) {
            const idx = tabbables.indexOf(el);
            const next = tabbables[(idx + 1) % tabbables.length];
            if (next && typeof next.focus === 'function') {
              let focusFired = false;
              const onFocus = () => { focusFired = true; };
              next.addEventListener('focus', onFocus, { once: true });
              next.focus();
              next.removeEventListener('focus', onFocus);
              if (!focusFired) {
                if (el && el !== document.body && el !== next) {
                  try { el.dispatchEvent(new FocusEvent('blur', { bubbles: false, relatedTarget: next })); } catch (_) {}
                  try { el.dispatchEvent(new FocusEvent('focusout', { bubbles: true, relatedTarget: next })); } catch (_) {}
                }
                try { next.dispatchEvent(new FocusEvent('focus', { bubbles: false, relatedTarget: el })); } catch (_) {}
                try { next.dispatchEvent(new FocusEvent('focusin', { bubbles: true, relatedTarget: el })); } catch (_) {}
              }
              const nextTag = next.tagName ? next.tagName.toLowerCase() : '';
              if (nextTag === 'input' || nextTag === 'textarea') {
                const len = (next.value || '').length;
                try { next.setSelectionRange(len, len); } catch (_) {}
              }
            }
          }
        } else if (key === 'Backspace') {
          if ((tag === 'input' || tag === 'textarea') && !el.disabled && !el.readOnly) {
            const val = el.value || '';
            let start = null, end = null;
            try { start = el.selectionStart; end = el.selectionEnd; } catch (_) {}
            let nextVal = val;
            let caret = null;
            if (typeof start === 'number' && typeof end === 'number') {
              if (start !== end) {
                nextVal = val.slice(0, start) + val.slice(end);
                caret = start;
              } else if (start > 0) {
                nextVal = val.slice(0, start - 1) + val.slice(start);
                caret = start - 1;
              }
            } else if (val.length > 0) {
              nextVal = val.slice(0, -1);
            }
            if (nextVal !== val) {
              setNativeValue(el, nextVal);
              if (caret !== null) {
                try { el.setSelectionRange(caret, caret); } catch (_) {}
              }
            }
          } else if (el && el.isContentEditable) {
            try { document.execCommand('delete', false); } catch (_) {}
          }
        } else if (key === 'Space') {
          if (tag === 'button' || role === 'button' || role === 'checkbox' ||
              (tag === 'input' && ['checkbox', 'radio', 'button', 'submit'].includes((el.type || '').toLowerCase()))) {
            if (typeof el.click === 'function') el.click();
          } else if ((tag === 'input' || tag === 'textarea') && !el.disabled && !el.readOnly) {
            const val = el.value || '';
            let start = null, end = null;
            try { start = el.selectionStart; end = el.selectionEnd; } catch (_) {}
            if (typeof start === 'number' && typeof end === 'number') {
              setNativeValue(el, val.slice(0, start) + ' ' + val.slice(end));
              try { el.setSelectionRange(start + 1, start + 1); } catch (_) {}
            } else {
              setNativeValue(el, val + ' ');
            }
          } else if (el && el.isContentEditable) {
            try { document.execCommand('insertText', false, ' '); } catch (_) {}
          } else {
            window.scrollBy({ top: Math.round((window.innerHeight || 800) * 0.75), behavior: 'instant' });
          }
        } else if (key === 'ArrowUp' || key === 'ArrowDown') {
          if (tag === 'select' && el.options && el.options.length > 0 && !el.disabled) {
            const delta = key === 'ArrowUp' ? -1 : 1;
            const nextIdx = Math.max(0, Math.min(el.options.length - 1, el.selectedIndex + delta));
            if (nextIdx !== el.selectedIndex) {
              el.selectedIndex = nextIdx;
              el.dispatchEvent(new Event('input', { bubbles: true }));
              el.dispatchEvent(new Event('change', { bubbles: true }));
            }
          } else if (tag !== 'input' && tag !== 'textarea' && !(el && el.isContentEditable)) {
            window.scrollBy({ top: key === 'ArrowUp' ? -120 : 120, behavior: 'instant' });
          }
        } else if (key === 'Escape') {
          if (el && el !== document.body && typeof el.blur === 'function') {
            try { el.blur(); } catch (_) {}
          }
        }
      }

      el.dispatchEvent(new KeyboardEvent('keyup', {
        key: meta.eventKey,
        code: meta.code,
        keyCode: meta.keyCode,
        which: meta.keyCode,
        bubbles: true
      }));
      return { ok: true };
    """#
}
