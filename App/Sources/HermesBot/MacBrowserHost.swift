import AppKit
import CryptoKit
import Darwin
import Foundation
import HermesBotCore
import SQLite3

/// Lock-protected PID tracker shared across actors and `NSApplication.willTerminateNotification`.
final class MacBrowserPIDTracker: @unchecked Sendable {
    static let shared = MacBrowserPIDTracker()

    private let lock = NSLock()
    private var trackedPIDs: Set<pid_t> = []

    private init() {}

    func register(_ pid: pid_t) {
        guard pid > 0 else { return }
        lock.lock()
        trackedPIDs.insert(pid)
        lock.unlock()
    }

    func unregister(_ pid: pid_t) {
        guard pid > 0 else { return }
        lock.lock()
        trackedPIDs.remove(pid)
        lock.unlock()
    }

    func terminateAllSync() {
        lock.lock()
        let pids = Array(trackedPIDs)
        trackedPIDs.removeAll()
        lock.unlock()
        for pid in pids where pid > 0 {
            kill(pid, SIGTERM)
        }
        if !pids.isEmpty {
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline {
                let alive = pids.filter { kill($0, 0) == 0 }
                if alive.isEmpty { break }
                Thread.sleep(forTimeInterval: 0.05)
            }
            for pid in pids where pid > 0 && kill(pid, 0) == 0 {
                kill(pid, SIGKILL)
            }
        }
    }
}

/// Process-wide registry ensuring one `MacBrowserHost` per gateway scope across reconnects
/// and guaranteeing every spawned Chromium child is terminated on app exit.
@MainActor
final class MacBrowserHostRegistry {
    static let shared = MacBrowserHostRegistry()

    private var hosts: [String: MacBrowserHost] = [:]
    private var installedTerminationObserver = false

    private init() {
        installTerminationObserver()
    }

    func host(for scopeKey: String) -> MacBrowserHost {
        if let existing = hosts[scopeKey] {
            return existing
        }
        let created = MacBrowserHost(scopeKey: scopeKey)
        hosts[scopeKey] = created
        return created
    }

    private func installTerminationObserver() {
        guard !installedTerminationObserver else { return }
        installedTerminationObserver = true
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { _ in
            MacBrowserPIDTracker.shared.terminateAllSync()
        }
    }

    /// Reconciles local disk state immediately when consent is revoked or a gateway is forgotten.
    func reconcilePolicy(scopeKey: String, remoteAccess: Bool, profile: MacBrowserProfile) async -> String? {
        let shouldDeleteSnapshot = (profile != .realProfile)
        if let existing = hosts[scopeKey] {
            if !remoteAccess || profile == .off {
                return await existing.stopBrowser(deleteRealProfileSnapshot: shouldDeleteSnapshot)
            }
            if shouldDeleteSnapshot {
                return await existing.stopRealProfileOnlyAndDeleteSnapshot()
            }
            return nil
        }
        if shouldDeleteSnapshot {
            return MacBrowserHost.deleteRealProfileSnapshot(forScope: scopeKey)
        }
        return nil
    }
}

/// macOS Chromium browser host for paired-Mac browser routing (`plugin.hermie-device.mac_browser`).
///
/// Launches local Chromium binary/binaries bound strictly to `127.0.0.1:0` (never exposed on LAN/WAN):
/// - `.dedicated`: per-profile isolated persistent bot profiles
///   (`~/Library/Application Support/Hermie/mac-browser/<scope>/dedicated/<profileKey>`),
///   zero personal cookies, `--use-mock-keychain`, separate Chromium instances per bot profile.
/// - `.realProfile`: explicit opt-in snapshot of the Mac's Chrome/Brave/Edge profile copied via
///   SQLite's online backup API (`sqlite3_backup_*`) with `0700`/`0600` permissions; revoking consent
///   immediately terminates Chromium and deletes the snapshot directory.
actor MacBrowserHost: MacBrowserBackend {
    struct BrowserProduct: Sendable, Equatable {
        let key: String
        let displayName: String
        let bundleID: String
        let executablePath: String
        let appBundlePath: String?
        let supportSubpath: [String]
        let isHeadlessShell: Bool

        var supportDirectory: URL {
            var url = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
            for part in supportSubpath {
                url.appendPathComponent(part, isDirectory: true)
            }
            return url
        }
    }

    private struct ProductSpec: Sendable {
        let key: String
        let displayName: String
        let bundleID: String
        let appRelativePath: String
        let supportSubpath: [String]
    }

    private static let productSpecs: [ProductSpec] = [
        ProductSpec(
            key: "chrome",
            displayName: "Google Chrome",
            bundleID: "com.google.chrome",
            appRelativePath: "Google Chrome.app/Contents/MacOS/Google Chrome",
            supportSubpath: ["Google", "Chrome"]
        ),
        ProductSpec(
            key: "brave",
            displayName: "Brave Browser",
            bundleID: "com.brave.browser",
            appRelativePath: "Brave Browser.app/Contents/MacOS/Brave Browser",
            supportSubpath: ["BraveSoftware", "Brave-Browser"]
        ),
        ProductSpec(
            key: "brave-origin",
            displayName: "Brave Origin",
            bundleID: "com.brave.browser.origin",
            appRelativePath: "Brave Origin.app/Contents/MacOS/Brave Origin",
            supportSubpath: ["BraveSoftware", "Brave-Origin"]
        ),
        ProductSpec(
            key: "edge",
            displayName: "Microsoft Edge",
            bundleID: "com.microsoft.edgemac",
            appRelativePath: "Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
            supportSubpath: ["Microsoft Edge"]
        ),
        ProductSpec(
            key: "chromium",
            displayName: "Chromium",
            bundleID: "org.chromium.chromium",
            appRelativePath: "Chromium.app/Contents/MacOS/Chromium",
            supportSubpath: ["Chromium"]
        ),
    ]

    private static let idleTimeout: Duration = .seconds(600)
    private static let launchTimeout: TimeInterval = 15.0
    private static let discoveryCacheTTL: TimeInterval = 30.0
    private static let pidFileName = "hermie-chromium.pid"

    private struct BrowserInstance {
        let slot: String
        let instanceID: String
        let mode: MacBrowserProfile
        let browserName: String
        let profileDir: URL
        let downloadsDir: URL
        let process: Process
        let port: Int
        let browserWSPath: String
        var idleReapTask: Task<Void, Never>?
    }

    private struct SocketEntry {
        let slot: String
        let downloadsDir: URL
        let task: URLSessionWebSocketTask
        let reader: Task<Void, Never>
        let onMessage: @Sendable (String) -> Void
    }

    private let baseDirectory: URL
    private let idleDuration: Duration
    private let loopbackSession: URLSession

    private var instances: [String: BrowserInstance] = [:]
    private var sockets: [String: SocketEntry] = [:]
    private var cachedDiscovery: (at: Date, mode: MacBrowserProfile, product: BrowserProduct?)?

    nonisolated static func scopedDirectory(forScope scopeKey: String, baseRoot: URL? = nil) -> URL {
        let digest = SHA256.hash(data: Data(scopeKey.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let root = baseRoot ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Hermie/mac-browser", isDirectory: true)
        return root.appendingPathComponent(digest, isDirectory: true)
    }

    /// Deletes the real-profile snapshot directory for `scopeKey` unconditionally, returning a
    /// human-readable error if removal fails (never silently swallowing deletion failures).
    nonisolated static func deleteRealProfileSnapshot(forScope scopeKey: String, baseRoot: URL? = nil) -> String? {
        let snapshotDir = scopedDirectory(forScope: scopeKey, baseRoot: baseRoot)
            .appendingPathComponent("real-profile", isDirectory: true)
        return removeSnapshotDirectory(snapshotDir)
    }

    nonisolated private static func removeSnapshotDirectory(_ snapshotDir: URL) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: snapshotDir.path) else { return nil }
        terminateLeftoverPID(in: snapshotDir)
        do {
            try fm.removeItem(at: snapshotDir)
            return nil
        } catch {
            return "Couldn’t delete the saved browser snapshot copy: \(error.localizedDescription)"
        }
    }

    init(scopeKey: String, baseRoot: URL? = nil, idleDuration: Duration = MacBrowserHost.idleTimeout) {
        self.baseDirectory = Self.scopedDirectory(forScope: scopeKey, baseRoot: baseRoot)
        self.idleDuration = idleDuration

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 15
        self.loopbackSession = URLSession(configuration: config)
    }

    deinit {
        for inst in instances.values {
            inst.idleReapTask?.cancel()
            if inst.process.isRunning {
                Self.terminateProcess(inst.process)
            }
            MacBrowserPIDTracker.shared.unregister(inst.process.processIdentifier)
        }
        loopbackSession.invalidateAndCancel()
    }

    // MARK: - Discovery

    private nonisolated static func installedProducts() -> [BrowserProduct] {
        let fm = FileManager.default
        let roots = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true),
        ]
        var found: [BrowserProduct] = []
        for spec in productSpecs {
            for root in roots {
                let execURL = root.appendingPathComponent(spec.appRelativePath)
                if fm.isExecutableFile(atPath: execURL.path) {
                    let appPath = root.appendingPathComponent(spec.appRelativePath.components(separatedBy: ".app/").first.map { $0 + ".app" } ?? "").path
                    found.append(BrowserProduct(
                        key: spec.key,
                        displayName: spec.displayName,
                        bundleID: spec.bundleID,
                        executablePath: execURL.path,
                        appBundlePath: appPath,
                        supportSubpath: spec.supportSubpath,
                        isHeadlessShell: false
                    ))
                    break
                }
            }
        }
        return found
    }

    /// Detects the Mac's default stable Chromium browser (or falls back to the first installed
    /// Chrome/Brave/Edge with a profile) for opt-in real-profile snapshotting.
    nonisolated static func detectRealProfileBrowser() -> BrowserProduct? {
        let fm = FileManager.default
        let products = installedProducts().filter { fm.fileExists(atPath: $0.supportDirectory.path) }
        if let appURL = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!),
           let bundleID = Bundle(url: appURL)?.bundleIdentifier?.lowercased(),
           let matched = products.first(where: { $0.bundleID == bundleID }) {
            return matched
        }
        return products.first
    }

    /// Detects the best Chromium binary for isolated `.dedicated` mode, checking `/Applications`,
    /// `~/Applications`, and Playwright's cached `chrome-headless-shell` / `headless_shell` sorted numerically.
    nonisolated static func detectDedicatedBrowser() -> BrowserProduct? {
        if let installed = installedProducts().first {
            return installed
        }
        let fm = FileManager.default
        let cache = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/ms-playwright", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil) {
            let shells = items
                .filter { $0.lastPathComponent.hasPrefix("chromium_headless_shell-") }
                .sorted { lhs, rhs in
                    let lRev = Int(lhs.lastPathComponent.split(separator: "-").last ?? "") ?? 0
                    let rRev = Int(rhs.lastPathComponent.split(separator: "-").last ?? "") ?? 0
                    return lRev > rRev
                }
            for dir in shells {
                if let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) {
                    while let next = enumerator.nextObject() as? URL {
                        let name = next.lastPathComponent
                        if (name == "chrome-headless-shell" || name == "headless_shell"),
                           fm.isExecutableFile(atPath: next.path) {
                            return BrowserProduct(
                                key: "chromium-headless-shell",
                                displayName: "Chromium",
                                bundleID: "",
                                executablePath: next.path,
                                appBundlePath: nil,
                                supportSubpath: [],
                                isHeadlessShell: true
                            )
                        }
                    }
                }
            }
        }
        return nil
    }

    private func cachedProduct(for mode: MacBrowserProfile) -> BrowserProduct? {
        let now = Date()
        if let cached = cachedDiscovery, cached.mode == mode, now.timeIntervalSince(cached.at) < Self.discoveryCacheTTL {
            return cached.product
        }
        let detected = (mode == .realProfile ? Self.detectRealProfileBrowser() : Self.detectDedicatedBrowser())
        cachedDiscovery = (now, mode, detected)
        return detected
    }

    private nonisolated static func cleanUserAgent(for product: BrowserProduct) -> String {
        var major = "136"
        if let appPath = product.appBundlePath,
           let plist = Bundle(path: appPath)?.infoDictionary,
           let version = plist["CFBundleShortVersionString"] as? String,
           let first = version.split(separator: ".").first,
           let num = Int(first), num >= 100 {
            major = String(num)
        }
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(major).0.0.0 Safari/537.36"
    }

    private nonisolated static func sanitizeSlot(_ profileKey: String, mode: MacBrowserProfile) -> String {
        if mode == .realProfile { return "shared" }
        let cleaned = profileKey.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        return cleaned.isEmpty ? "default" : String(cleaned.prefix(64))
    }

    // MARK: - MacBrowserBackend

    func currentDescriptor(for mode: MacBrowserProfile) async -> MacBrowserDescriptor {
        pruneDeadInstances()
        let liveInstances = instances.values.filter { $0.mode == mode && $0.process.isRunning && $0.port > 0 }
        if let first = liveInstances.first {
            let slotMap = Dictionary(uniqueKeysWithValues: liveInstances.map { ($0.slot, $0.instanceID) })
            return MacBrowserDescriptor(
                browserName: first.browserName,
                running: true,
                available: true,
                slots: slotMap
            )
        }
        let detected = cachedProduct(for: mode)
        return MacBrowserDescriptor(
            browserName: detected?.displayName ?? "",
            running: false,
            available: detected != nil,
            slots: [:]
        )
    }

    func ensureBrowser(mode: MacBrowserProfile, profileKey: String) async -> MacBrowserReadyResult {
        guard mode != .off else {
            return MacBrowserReadyResult(ok: false, browserName: "", mode: .off, error: "Mac browser hosting is off.")
        }
        pruneDeadInstances()
        let slot = Self.sanitizeSlot(profileKey, mode: mode)

        // Never run mixed `.dedicated` and `.realProfile` instances at the same time.
        let wrongModeSlots = instances.values.filter { $0.mode != mode }.map(\.slot)
        for oldSlot in wrongModeSlots {
            await stopSlot(oldSlot)
        }
        if mode != .realProfile,
           let cleanupErr = Self.removeSnapshotDirectory(baseDirectory.appendingPathComponent("real-profile", isDirectory: true)) {
            return MacBrowserReadyResult(ok: false, browserName: "", mode: mode, error: cleanupErr)
        }

        if let existing = instances[slot], existing.mode == mode, existing.process.isRunning, existing.port > 0 {
            resetIdleTimer(for: slot)
            return MacBrowserReadyResult(
                ok: true,
                browserName: existing.browserName,
                mode: mode,
                slotInstanceID: existing.instanceID
            )
        }

        let product: BrowserProduct?
        let profileDir: URL
        if mode == .realProfile {
            product = Self.detectRealProfileBrowser()
            guard let chosen = product else {
                return MacBrowserReadyResult(
                    ok: false,
                    browserName: "",
                    mode: mode,
                    error: "No supported Chrome, Brave, or Edge profile found on this Mac."
                )
            }
            profileDir = baseDirectory.appendingPathComponent("real-profile", isDirectory: true)
            Self.terminateLeftoverPID(in: profileDir)
            if let snapshotError = Self.snapshotRealProfile(product: chosen, destination: profileDir) {
                return MacBrowserReadyResult(ok: false, browserName: chosen.displayName, mode: mode, error: snapshotError)
            }
        } else {
            product = Self.detectDedicatedBrowser()
            guard product != nil else {
                return MacBrowserReadyResult(
                    ok: false,
                    browserName: "",
                    mode: mode,
                    error: "Install Chrome, Brave, Edge, or Chromium on this Mac to host remote browsing."
                )
            }
            let dedicatedRoot = baseDirectory.appendingPathComponent("dedicated", isDirectory: true)
            profileDir = dedicatedRoot.appendingPathComponent(slot, isDirectory: true)
            do {
                try Self.ensurePrivateDirectory(baseDirectory)
                try Self.ensurePrivateDirectory(dedicatedRoot)
                try Self.ensurePrivateDirectory(profileDir)
            } catch {
                return MacBrowserReadyResult(ok: false, browserName: product?.displayName ?? "", mode: mode, error: "Could not prepare browser profile directory.")
            }
            Self.terminateLeftoverPID(in: profileDir)
        }

        guard let chosen = product else {
            return MacBrowserReadyResult(ok: false, browserName: "", mode: mode, error: "Browser unavailable.")
        }
        let downloadsDir = profileDir.appendingPathComponent("Downloads", isDirectory: true)
        do {
            try Self.ensurePrivateDirectory(downloadsDir)
        } catch {
            return MacBrowserReadyResult(ok: false, browserName: chosen.displayName, mode: mode, error: "Could not prepare browser downloads directory.")
        }
        Self.pinDefaultDownloadDirectory(downloadsDir, in: profileDir)
        Self.removeSingletonLeftovers(in: profileDir)
        let activePortFile = profileDir.appendingPathComponent("DevToolsActivePort")
        try? FileManager.default.removeItem(at: activePortFile)

        var args: [String] = []
        if !chosen.isHeadlessShell {
            args.append("--headless=new")
        }
        args.append(contentsOf: [
            "--remote-debugging-address=127.0.0.1",
            "--remote-debugging-port=0",
            "--user-data-dir=\(profileDir.path)",
            "--user-agent=\(Self.cleanUserAgent(for: chosen))",
            "--disable-blink-features=AutomationControlled",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-background-networking",
            "--disable-component-update",
            "--disable-default-apps",
            "--disable-sync",
            "--window-size=1280,800",
        ])
        if mode == .realProfile {
            args.append(contentsOf: [
                "--disable-hang-monitor",
                "--disable-popup-blocking",
                "--disable-prompt-on-repost",
                "--disable-features=Translate,KeychainKeyProviderUserDataDirProtection",
            ])
        } else {
            args.append(contentsOf: [
                "--use-mock-keychain",
                "--disable-features=Translate",
            ])
        }
        args.append("about:blank")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: chosen.executablePath)
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return MacBrowserReadyResult(ok: false, browserName: chosen.displayName, mode: mode, error: "Failed to launch \(chosen.displayName).")
        }

        let pid = proc.processIdentifier
        MacBrowserPIDTracker.shared.register(pid)
        Self.writePIDFile(pid: pid, executable: chosen.executablePath, in: profileDir)

        let deadline = Date().addingTimeInterval(Self.launchTimeout)
        var discoveredPort = 0
        var discoveredPath = ""
        while Date() < deadline {
            if !proc.isRunning {
                MacBrowserPIDTracker.shared.unregister(pid)
                Self.removePIDFile(in: profileDir)
                return MacBrowserReadyResult(ok: false, browserName: chosen.displayName, mode: mode, error: "\(chosen.displayName) exited before opening DevTools.")
            }
            if let text = try? String(contentsOf: activePortFile, encoding: .utf8) {
                let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if lines.count >= 2, let port = Int(lines[0]), (1...65535).contains(port), lines[1].hasPrefix("/devtools/") {
                    discoveredPort = port
                    discoveredPath = lines[1]
                    break
                }
            }
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                Self.terminateProcess(proc)
                MacBrowserPIDTracker.shared.unregister(pid)
                Self.removePIDFile(in: profileDir)
                return MacBrowserReadyResult(ok: false, browserName: chosen.displayName, mode: mode, error: "Browser launch cancelled.")
            }
        }

        guard discoveredPort > 0, !discoveredPath.isEmpty else {
            Self.terminateProcess(proc)
            MacBrowserPIDTracker.shared.unregister(pid)
            Self.removePIDFile(in: profileDir)
            return MacBrowserReadyResult(ok: false, browserName: chosen.displayName, mode: mode, error: "Timed out waiting for \(chosen.displayName) DevTools port.")
        }

        let instanceID = UUID().uuidString
        instances[slot] = BrowserInstance(
            slot: slot,
            instanceID: instanceID,
            mode: mode,
            browserName: chosen.displayName,
            profileDir: profileDir,
            downloadsDir: downloadsDir,
            process: proc,
            port: discoveredPort,
            browserWSPath: discoveredPath,
            idleReapTask: nil
        )
        resetIdleTimer(for: slot)
        return MacBrowserReadyResult(
            ok: true,
            browserName: chosen.displayName,
            mode: mode,
            slotInstanceID: instanceID
        )
    }

    func stopBrowser(deleteRealProfileSnapshot: Bool) async -> String? {
        await closeAllWebSockets()
        for slot in Array(instances.keys) {
            await stopSlot(slot)
        }
        if deleteRealProfileSnapshot {
            return Self.removeSnapshotDirectory(baseDirectory.appendingPathComponent("real-profile", isDirectory: true))
        }
        return nil
    }

    func stopRealProfileOnlyAndDeleteSnapshot() async -> String? {
        let realSlots = instances.values.filter { $0.mode == .realProfile }.map(\.slot)
        for slot in realSlots {
            await closeSocketsForSlot(slot)
            await stopSlot(slot)
        }
        return Self.removeSnapshotDirectory(baseDirectory.appendingPathComponent("real-profile", isDirectory: true))
    }

    func openWebSocket(
        connID: String,
        kind: String,
        targetID: String,
        mode: MacBrowserProfile,
        profileKey: String,
        slotInstanceID: String,
        onMessage: @escaping @Sendable (String) -> Void,
        onClose: @escaping @Sendable (String) -> Void
    ) async -> (ok: Bool, error: String) {
        pruneDeadInstances()
        let slot = Self.sanitizeSlot(profileKey, mode: mode)
        // Never silently relaunch a dead/reaped Chromium inside `openWebSocket`: a route token must
        // only ever attach to the exact Chromium process generation it was issued for.
        guard let instance = instances[slot],
              instance.mode == mode,
              instance.process.isRunning,
              instance.port > 0,
              (slotInstanceID.isEmpty || instance.instanceID == slotInstanceID) else {
            return (false, "Browser instance retired.")
        }

        let wsPath: String
        if kind == "page" {
            guard !targetID.isEmpty, targetID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._:-".contains($0)) }) else {
                return (false, "Invalid target ID")
            }
            wsPath = "/devtools/page/\(targetID)"
        } else {
            wsPath = instance.browserWSPath
        }
        guard let url = URL(string: "ws://127.0.0.1:\(instance.port)\(wsPath)") else {
            return (false, "Invalid loopback DevTools URL")
        }

        await closeWebSocket(connID: connID)
        instances[slot]?.idleReapTask?.cancel()
        instances[slot]?.idleReapTask = nil

        let task = loopbackSession.webSocketTask(with: url)
        task.maximumMessageSize = 32 * 1024 * 1024
        task.resume()

        let pingOK: Bool = await withCheckedContinuation { continuation in
            task.sendPing { error in
                continuation.resume(returning: error == nil)
            }
        }
        guard pingOK else {
            task.cancel(with: .abnormalClosure, reason: nil)
            return (false, "Could not attach to local Chromium WebSocket.")
        }

        let reader = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    switch message {
                    case .string(let text):
                        onMessage(text)
                    case .data(let data):
                        onMessage(String(decoding: data, as: UTF8.self))
                    @unknown default:
                        break
                    }
                } catch {
                    onClose("closed")
                    await self?.didCloseSocket(connID: connID)
                    return
                }
            }
        }
        sockets[connID] = SocketEntry(
            slot: slot,
            downloadsDir: instance.downloadsDir,
            task: task,
            reader: reader,
            onMessage: onMessage
        )
        return (true, "")
    }

    @discardableResult
    func sendWebSocket(connID: String, text: String) async -> Bool {
        guard let entry = sockets[connID] else { return false }
        // Fail closed & forward ONLY the re-serialized, validated CDP JSON object so parser
        // differentials (duplicate keys, invalid surrogates) can never reach local Chromium.
        let sanitized: String
        switch Self.sanitizeAndGuardCDPFrame(text: text, allowedDownloadsDir: entry.downloadsDir) {
        case .success(let cleanText):
            sanitized = cleanText
        case .failure(let errorReply):
            entry.onMessage(errorReply.replyJSON)
            return true
        }
        do {
            try await entry.task.send(.string(sanitized))
            return true
        } catch {
            await closeWebSocket(connID: connID)
            return false
        }
    }

    func closeWebSocket(connID: String) async {
        guard let entry = sockets.removeValue(forKey: connID) else { return }
        entry.reader.cancel()
        entry.task.cancel(with: .normalClosure, reason: nil)
        if !sockets.values.contains(where: { $0.slot == entry.slot }) {
            resetIdleTimer(for: entry.slot)
        }
    }

    func closeAllWebSockets() async {
        for entry in sockets.values {
            entry.reader.cancel()
            entry.task.cancel(with: .goingAway, reason: nil)
        }
        sockets.removeAll()
        for slot in Array(instances.keys) {
            resetIdleTimer(for: slot)
        }
    }

    private func closeSocketsForSlot(_ slot: String) async {
        for (cid, entry) in sockets where entry.slot == slot {
            entry.reader.cancel()
            entry.task.cancel(with: .goingAway, reason: nil)
            sockets.removeValue(forKey: cid)
        }
    }

    private func didCloseSocket(connID: String) {
        guard let entry = sockets.removeValue(forKey: connID) else { return }
        entry.reader.cancel()
        if !sockets.values.contains(where: { $0.slot == entry.slot }) {
            resetIdleTimer(for: entry.slot)
        }
    }

    private func pruneDeadInstances() {
        for (slot, inst) in instances where !inst.process.isRunning {
            inst.idleReapTask?.cancel()
            MacBrowserPIDTracker.shared.unregister(inst.process.processIdentifier)
            Self.removePIDFile(in: inst.profileDir)
            instances.removeValue(forKey: slot)
        }
    }

    private func stopSlot(_ slot: String) async {
        await closeSocketsForSlot(slot)
        guard let inst = instances.removeValue(forKey: slot) else { return }
        inst.idleReapTask?.cancel()
        Self.terminateProcess(inst.process)
        MacBrowserPIDTracker.shared.unregister(inst.process.processIdentifier)
        Self.removePIDFile(in: inst.profileDir)
    }

    private func resetIdleTimer(for slot: String) {
        guard instances[slot] != nil else { return }
        instances[slot]?.idleReapTask?.cancel()
        guard !sockets.values.contains(where: { $0.slot == slot }) else { return }
        let wait = idleDuration
        instances[slot]?.idleReapTask = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            await self.reapIfIdle(slot: slot)
        }
    }

    private func reapIfIdle(slot: String) async {
        guard !sockets.values.contains(where: { $0.slot == slot }),
              instances[slot]?.process.isRunning == true else { return }
        await stopSlot(slot)
    }

    // MARK: - Process & Leftover PID Management

    private nonisolated static func writePIDFile(pid: pid_t, executable: String, in dir: URL) {
        let file = dir.appendingPathComponent(pidFileName)
        let content = "\(pid)\n\(executable)\n"
        try? content.write(to: file, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private nonisolated static func removePIDFile(in dir: URL) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(pidFileName))
    }

    /// Terminates a leftover Hermie-owned Chromium process holding `dir` after a prior crash,
    /// verifying its live executable path via `proc_pidpath` so an unrelated recycled PID is never touched.
    private nonisolated static func terminateLeftoverPID(in dir: URL) {
        let file = dir.appendingPathComponent(pidFileName)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        guard let first = lines.first, let pid = pid_t(first), pid > 0, lines.count >= 2 else {
            removePIDFile(in: dir)
            return
        }
        let expectedExec = lines[1]
        if kill(pid, 0) == 0 {
            var pathBuf = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
            let len = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
            if len > 0 {
                let actualExec = String(decoding: pathBuf.prefix(Int(len)), as: UTF8.self)
                if actualExec == expectedExec {
                    kill(pid, SIGTERM)
                    let deadline = Date().addingTimeInterval(3.0)
                    while Date() < deadline && kill(pid, 0) == 0 {
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                    if kill(pid, 0) == 0 {
                        kill(pid, SIGKILL)
                    }
                }
            }
        }
        removePIDFile(in: dir)
    }

    private nonisolated static func terminateProcess(_ proc: Process) {
        guard proc.isRunning else { return }
        proc.terminate()
        let deadline = Date().addingTimeInterval(3.0)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
        }
    }

    private nonisolated static func ensurePrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private nonisolated static func removeSingletonLeftovers(in dir: URL) {
        for name in ["SingletonLock", "SingletonSocket", "SingletonCookie"] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    // MARK: - Real-Profile SQLite Snapshot

    /// Snapshots the active profile of Chrome/Brave/Edge into a clean `destination` using SQLite's
    /// online backup API for `Cookies` so a running personal browser is never corrupted or raw-copied.
    nonisolated static func snapshotRealProfile(
        product: BrowserProduct,
        destination: URL,
        sourceRootOverride: URL? = nil
    ) -> String? {
        let fm = FileManager.default
        let srcRoot = sourceRootOverride ?? product.supportDirectory
        guard fm.fileExists(atPath: srcRoot.path) else {
            return "Profile directory for \(product.displayName) was not found."
        }
        let sourceProfileName = lastUsedProfileName(in: srcRoot) ?? "Default"
        let srcProfileDir = srcRoot.appendingPathComponent(sourceProfileName, isDirectory: true)
        guard fm.fileExists(atPath: srcProfileDir.path) else {
            return "Active profile for \(product.displayName) was not found."
        }

        do {
            try ensurePrivateDirectory(destination.deletingLastPathComponent())
            try ensurePrivateDirectory(destination)
            let dstDefault = destination.appendingPathComponent("Default", isDirectory: true)
            // Rebuild Default cleanly so stale files from a previous profile layout never linger.
            if fm.fileExists(atPath: dstDefault.path) {
                try fm.removeItem(at: dstDefault)
            }
            let dstNetwork = dstDefault.appendingPathComponent("Network", isDirectory: true)
            try ensurePrivateDirectory(dstDefault)
            try ensurePrivateDirectory(dstNetwork)

            syncLocalState(from: srcRoot, to: destination, sourceProfile: sourceProfileName)

            for rel in ["Preferences", "Secure Preferences", "Network/TransportSecurity"] {
                let s = srcProfileDir.appendingPathComponent(rel)
                let d = dstDefault.appendingPathComponent(rel)
                if fm.fileExists(atPath: s.path) {
                    try? fm.copyItem(at: s, to: d)
                    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: d.path)
                }
            }

            // Best-effort copy of Local Storage (skipping any active LOCK file).
            let srcLocalStorage = srcProfileDir.appendingPathComponent("Local Storage/leveldb", isDirectory: true)
            if fm.fileExists(atPath: srcLocalStorage.path) {
                let dstLocalStorage = dstDefault.appendingPathComponent("Local Storage/leveldb", isDirectory: true)
                try? ensurePrivateDirectory(dstLocalStorage.deletingLastPathComponent())
                try? ensurePrivateDirectory(dstLocalStorage)
                if let entries = try? fm.contentsOfDirectory(at: srcLocalStorage, includingPropertiesForKeys: nil) {
                    for entry in entries where entry.lastPathComponent != "LOCK" {
                        let dstItem = dstLocalStorage.appendingPathComponent(entry.lastPathComponent)
                        try? fm.copyItem(at: entry, to: dstItem)
                        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dstItem.path)
                    }
                }
            }

            let cookieCandidates = ["Network/Cookies", "Cookies"]
            var copiedAnyCookieDB = false
            for rel in cookieCandidates {
                let srcDB = srcProfileDir.appendingPathComponent(rel)
                guard fm.fileExists(atPath: srcDB.path) else { continue }
                let dstDB = dstDefault.appendingPathComponent(rel)
                try ensurePrivateDirectory(dstDB.deletingLastPathComponent())
                if let err = sqliteOnlineBackup(from: srcDB, to: dstDB, timeoutSeconds: 5.0) {
                    return "Could not snapshot \(product.displayName) cookies (\(err))."
                }
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dstDB.path)
                copiedAnyCookieDB = true
            }
            if !copiedAnyCookieDB {
                return "No session cookie database found in \(product.displayName)."
            }

            removeSingletonLeftovers(in: destination)
            return nil
        } catch {
            return "Could not snapshot \(product.displayName) profile."
        }
    }

    private nonisolated static func lastUsedProfileName(in root: URL) -> String? {
        let localState = root.appendingPathComponent("Local State")
        guard let data = try? Data(contentsOf: localState),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let profile = json["profile"] as? [String: Any],
              let last = profile["last_used"] as? String, !last.isEmpty else {
            return nil
        }
        return last
    }

    private nonisolated static func syncLocalState(from srcRoot: URL, to dstRoot: URL, sourceProfile: String) {
        let srcFile = srcRoot.appendingPathComponent("Local State")
        let dstFile = dstRoot.appendingPathComponent("Local State")
        guard let data = try? Data(contentsOf: srcFile),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if var profile = json["profile"] as? [String: Any] {
            if let cache = profile["info_cache"] as? [String: Any],
               let entry = cache[sourceProfile] ?? cache["Default"] {
                profile["info_cache"] = ["Default": entry]
            }
            profile["last_used"] = "Default"
            profile["last_active_profiles"] = ["Default"]
            json["profile"] = profile
        }
        if let out = try? JSONSerialization.data(withJSONObject: json) {
            try? out.write(to: dstFile, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dstFile.path)
        }
    }

    /// Consistent read-only SQLite backup using `sqlite3_backup_init`/`sqlite3_backup_step`.
    nonisolated static func sqliteOnlineBackup(from src: URL, to dst: URL, timeoutSeconds: TimeInterval) -> String? {
        var srcDB: OpaquePointer?
        var dstDB: OpaquePointer?
        defer {
            if let dstDB { sqlite3_close(dstDB) }
            if let srcDB { sqlite3_close(srcDB) }
        }
        let srcFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        let srcURI = src.absoluteString + "?mode=ro"
        guard sqlite3_open_v2(srcURI, &srcDB, srcFlags, nil) == SQLITE_OK, let srcDB else {
            return "could not open source SQLite DB"
        }
        let dstFlags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(dst.path, &dstDB, dstFlags, nil) == SQLITE_OK, let dstDB else {
            return "could not open destination SQLite DB"
        }
        guard let backup = sqlite3_backup_init(dstDB, "main", srcDB, "main") else {
            return "sqlite3_backup_init failed"
        }
        var backupResult: String?
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while true {
            let rc = sqlite3_backup_step(backup, 256)
            if rc == SQLITE_DONE {
                backupResult = nil
                break
            }
            if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                if Date() >= deadline {
                    backupResult = "browser holds a write lock on Cookies"
                    break
                }
                Thread.sleep(forTimeInterval: 0.1)
                continue
            }
            if rc != SQLITE_OK {
                backupResult = "SQLite backup error \(rc)"
                break
            }
        }
        sqlite3_backup_finish(backup)
        if let backupResult {
            return backupResult
        }
        if sqlite3_exec(dstDB, "PRAGMA journal_mode=DELETE;", nil, nil, nil) != SQLITE_OK {
            return "could not finalize SQLite journal mode"
        }
        return nil
    }

    // MARK: - Mac-Side CDP File & Escape Security Guard

    /// Pins Chromium's default download directory inside the isolated profile directory so even
    /// clicks without an explicit `setDownloadBehavior` never write to `~/Downloads`.
    private nonisolated static func pinDefaultDownloadDirectory(_ downloadsDir: URL, in profileDir: URL) {
        let fm = FileManager.default
        let defaultDir = profileDir.appendingPathComponent("Default", isDirectory: true)
        let prefsFile = defaultDir.appendingPathComponent("Preferences")
        try? ensurePrivateDirectory(defaultDir)
        var prefs: [String: Any] = [:]
        if let data = try? Data(contentsOf: prefsFile),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            prefs = existing
        }
        var download = (prefs["download"] as? [String: Any]) ?? [:]
        download["default_directory"] = downloadsDir.path
        download["prompt_for_download"] = false
        download["directory_upgrade"] = true
        prefs["download"] = download
        var savefile = (prefs["savefile"] as? [String: Any]) ?? [:]
        savefile["default_directory"] = downloadsDir.path
        prefs["savefile"] = savefile
        if let out = try? JSONSerialization.data(withJSONObject: prefs) {
            try? out.write(to: prefsFile, options: [.atomic])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: prefsFile.path)
        }
    }

    struct BlockedCDPError: Error, Sendable {
        let replyJSON: String
    }

    /// Parses, validates, and re-serializes an incoming CDP JSON frame BEFORE it reaches local Chromium,
    /// failing closed on malformed JSON and enforcing Mac host file-access boundaries even when Full access is off.
    nonisolated static func sanitizeAndGuardCDPFrame(
        text: String,
        allowedDownloadsDir: URL,
        depth: Int = 0
    ) -> Result<String, BlockedCDPError> {
        guard depth < 4 else {
            return .failure(BlockedCDPError(replyJSON: blockedCDPErrorReply(for: [:], reason: "nested CDP envelope depth exceeded")))
        }
        guard let data = text.data(using: .utf8),
              var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let method = json["method"] as? String,
              !method.isEmpty else {
            return .failure(BlockedCDPError(replyJSON: blockedCDPErrorReply(for: [:], reason: "malformed CDP command frame")))
        }
        var params = (json["params"] as? [String: Any]) ?? [:]
        if json["params"] != nil && !(json["params"] is [String: Any]) {
            return .failure(BlockedCDPError(replyJSON: blockedCDPErrorReply(for: json, reason: "invalid CDP params object")))
        }

        switch method {
        case "Target.exposeDevToolsProtocol":
            return .failure(BlockedCDPError(replyJSON: blockedCDPErrorReply(
                for: json,
                reason: "Target.exposeDevToolsProtocol is disabled on paired Mac browsers"
            )))

        case "Target.sendMessageToTarget":
            guard let innerText = params["message"] as? String else {
                return .failure(BlockedCDPError(replyJSON: blockedCDPErrorReply(
                    for: json,
                    reason: "Target.sendMessageToTarget requires a JSON command string"
                )))
            }
            switch sanitizeAndGuardCDPFrame(text: innerText, allowedDownloadsDir: allowedDownloadsDir, depth: depth + 1) {
            case .success(let cleanInner):
                params["message"] = cleanInner
                json["params"] = params
            case .failure(let innerBlocked):
                return .failure(BlockedCDPError(replyJSON: blockedCDPErrorReply(
                    for: json,
                    reason: "nested Target.sendMessageToTarget command blocked (\(innerBlocked.replyJSON))"
                )))
            }

        case "Target.createTarget", "Page.navigate":
            if let rawURL = params["url"] as? String, !isAllowedNavigationURL(rawURL) {
                return .failure(BlockedCDPError(replyJSON: blockedCDPErrorReply(
                    for: json,
                    reason: "URL scheme is blocked on paired Mac browsers (only http, https, data, blob, and about:blank are allowed)"
                )))
            }

        case "DOM.setFileInputFiles":
            guard let files = params["files"] as? [Any] else {
                return .failure(BlockedCDPError(replyJSON: blockedCDPErrorReply(
                    for: json,
                    reason: "DOM.setFileInputFiles requires an explicit list of allowed files"
                )))
            }
            if let reason = validateFilePaths(files, allowedDownloadsDir: allowedDownloadsDir) {
                return .failure(BlockedCDPError(replyJSON: blockedCDPErrorReply(for: json, reason: reason)))
            }

        case "Input.dispatchDragEvent":
            if let dragData = params["data"] as? [String: Any], let rawFiles = dragData["files"] {
                guard let files = rawFiles as? [Any] else {
                    return .failure(BlockedCDPError(replyJSON: blockedCDPErrorReply(
                        for: json,
                        reason: "invalid drag files payload"
                    )))
                }
                if let reason = validateFilePaths(files, allowedDownloadsDir: allowedDownloadsDir) {
                    return .failure(BlockedCDPError(replyJSON: blockedCDPErrorReply(for: json, reason: reason)))
                }
            } else if params["data"] != nil && !(params["data"] is [String: Any]) {
                return .failure(BlockedCDPError(replyJSON: blockedCDPErrorReply(
                    for: json,
                    reason: "invalid drag event data"
                )))
            }

        case "Browser.setDownloadBehavior", "Page.setDownloadBehavior":
            let behavior = (params["behavior"] as? String ?? "").lowercased()
            if behavior == "deny" {
                break
            }
            if behavior == "allow" || behavior == "allowandname" {
                guard let path = params["downloadPath"] as? String,
                      !path.isEmpty,
                      !path.contains("\0"),
                      isPathInsideDirectory(path, allowedDir: allowedDownloadsDir) else {
                    return .failure(BlockedCDPError(replyJSON: blockedCDPErrorReply(
                        for: json,
                        reason: "download path outside Hermie browser downloads folder is blocked"
                    )))
                }
            } else {
                return .failure(BlockedCDPError(replyJSON: blockedCDPErrorReply(
                    for: json,
                    reason: "download behavior '\(behavior)' is blocked; use 'deny' or the isolated downloads folder"
                )))
            }

        default:
            break
        }

        guard let reserialized = try? JSONSerialization.data(withJSONObject: json),
              let cleanText = String(data: reserialized, encoding: .utf8) else {
            return .failure(BlockedCDPError(replyJSON: blockedCDPErrorReply(
                for: json,
                reason: "could not re-serialize validated CDP frame"
            )))
        }
        return .success(cleanText)
    }

    private nonisolated static func validateFilePaths(_ files: [Any], allowedDownloadsDir: URL) -> String? {
        for item in files {
            guard let path = item as? String, !path.isEmpty, !path.contains("\0") else {
                return "invalid file input path"
            }
            if !isPathInsideDirectory(path, allowedDir: allowedDownloadsDir) {
                return "file access outside Hermie browser downloads folder is blocked"
            }
        }
        return nil
    }

    /// Strict Unicode-scalar ASCII-scheme allowlist (immune to grapheme-cluster fusion such as
    /// `file:\u0301/...`, `file:\u200d/...`, `file:\ufe0f/...`). Permits ONLY `http`, `https`,
    /// `data`, `blob`, exact `about:blank` / `about:srcdoc`, and empty string `""`.
    private nonisolated static func isAllowedNavigationURL(_ raw: String) -> Bool {
        // Trim leading and trailing ASCII whitespace and C0 control scalars (0x00...0x20).
        let scalars = Array(raw.unicodeScalars)
        var start = 0
        var end = scalars.count
        while start < end && scalars[start].value <= 0x20 { start += 1 }
        while end > start && scalars[end - 1].value <= 0x20 { end -= 1 }
        if start == end { return true } // Empty URL in Target.createTarget opens about:blank.

        // Strip embedded ASCII tab/CR/LF as the WHATWG URL parser does before scanning the scheme.
        let filtered = scalars[start..<end].filter { $0.value != 0x09 && $0.value != 0x0A && $0.value != 0x0D }
        guard let colonIndex = filtered.firstIndex(where: { $0.value == 0x3A }) else {
            return false
        }
        let schemeScalars = filtered[..<colonIndex]
        guard !schemeScalars.isEmpty else { return false }

        // Require every scalar in the scheme to be pure ASCII [A-Za-z0-9+.-] (first must be alpha).
        var schemeBytes: [UInt8] = []
        schemeBytes.reserveCapacity(schemeScalars.count)
        for (idx, sc) in schemeScalars.enumerated() {
            guard sc.value <= 0x7F else { return false }
            let b = UInt8(sc.value)
            let isUpper = b >= 0x41 && b <= 0x5A
            let isLower = b >= 0x61 && b <= 0x7A
            let isDigit = b >= 0x30 && b <= 0x39
            let isPunct = b == 0x2B || b == 0x2D || b == 0x2E // + - .
            if idx == 0 {
                guard isUpper || isLower else { return false }
            } else {
                guard isUpper || isLower || isDigit || isPunct else { return false }
            }
            schemeBytes.append(isUpper ? b + 32 : b)
        }
        let scheme = String(decoding: schemeBytes, as: UTF8.self)
        switch scheme {
        case "http", "https", "data", "blob":
            return true
        case "about":
            let restScalars = filtered[filtered.index(after: colonIndex)...]
            var restBytes: [UInt8] = []
            for sc in restScalars {
                guard sc.value <= 0x7F else { return false }
                let b = UInt8(sc.value)
                restBytes.append((b >= 0x41 && b <= 0x5A) ? b + 32 : b)
            }
            let rest = String(decoding: restBytes, as: UTF8.self)
            return rest == "blank" || rest == "srcdoc"
        default:
            return false
        }
    }

    private nonisolated static func canonicalPath(_ rawPath: String) -> String {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: rawPath).standardizedFileURL
        // Walk up until an existing ancestor is found, resolve symlinks on that ancestor, then re-append tail.
        var cursor = url
        var tail: [String] = []
        while !fm.fileExists(atPath: cursor.path) && cursor.path != "/" {
            tail.append(cursor.lastPathComponent)
            cursor = cursor.deletingLastPathComponent()
        }
        var resolved = cursor.resolvingSymlinksInPath().standardizedFileURL
        for component in tail.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    private nonisolated static func isPathInsideDirectory(_ candidatePath: String, allowedDir: URL) -> Bool {
        let root = canonicalPath(allowedDir.path)
        let candidate = canonicalPath(candidatePath)
        return candidate == root || candidate.hasPrefix(root + "/")
    }

    private nonisolated static func blockedCDPErrorReply(for request: [String: Any], reason: String) -> String {
        var reply: [String: Any] = [
            "error": [
                "code": -32000,
                "message": "Blocked by Hermie Mac browser security policy: \(reason).",
            ],
        ]
        if let id = request["id"] {
            reply["id"] = id
        }
        if let sessionID = request["sessionId"] {
            reply["sessionId"] = sessionID
        }
        if let data = try? JSONSerialization.data(withJSONObject: reply) {
            return String(decoding: data, as: UTF8.self)
        }
        return #"{"error":{"code":-32000,"message":"Blocked by Hermie Mac browser security policy."}}"#
    }
}
