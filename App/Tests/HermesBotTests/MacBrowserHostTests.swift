import Foundation
import HermesBotCore
import HermesKit
import SQLite3
import Testing
@testable import HermesBot

@Suite(.timeLimit(.minutes(1)))
struct MacBrowserHostTests {
    @Test func sqliteOnlineBackupCopiesCommittedRowsAndNormalizesJournalMode() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hermie-sqlite-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("Cookies")
        let dst = dir.appendingPathComponent("Cookies-copy")

        var db: OpaquePointer?
        #expect(sqlite3_open(src.path, &db) == SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        #expect(sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE cookies(host TEXT, name TEXT); INSERT INTO cookies VALUES('example.com', 'sid');", nil, nil, nil) == SQLITE_OK)

        let err = MacBrowserHost.sqliteOnlineBackup(from: src, to: dst, timeoutSeconds: 5.0)
        #expect(err == nil)

        var verifyDB: OpaquePointer?
        #expect(sqlite3_open_v2(dst.path, &verifyDB, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { if let verifyDB { sqlite3_close(verifyDB) } }
        var stmt: OpaquePointer?
        try #require(sqlite3_prepare_v2(verifyDB, "SELECT host, name FROM cookies", -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        try #require(sqlite3_step(stmt) == SQLITE_ROW)
        #expect(String(cString: sqlite3_column_text(stmt, 0)) == "example.com")
        #expect(String(cString: sqlite3_column_text(stmt, 1)) == "sid")
    }

    @Test func deleteRealProfileSnapshotWorksWithoutActiveHostInstance() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hermie-snap-del-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let snapshotDir = MacBrowserHost.scopedDirectory(forScope: "scope-abc", baseRoot: dir)
            .appendingPathComponent("real-profile", isDirectory: true)
        try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: snapshotDir.appendingPathComponent("Cookies"))
        #expect(FileManager.default.fileExists(atPath: snapshotDir.path))

        let err = MacBrowserHost.deleteRealProfileSnapshot(forScope: "scope-abc", baseRoot: dir)
        #expect(err == nil)
        #expect(!FileManager.default.fileExists(atPath: snapshotDir.path))
    }

    @Test func snapshotRealProfileRebuildsCleanlyCopiesWALCookiesAndLocalStorage() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("hermie-real-snap-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let srcRoot = dir.appendingPathComponent("ChromeSupport", isDirectory: true)
        let profile2 = srcRoot.appendingPathComponent("Profile 2", isDirectory: true)
        let networkDir = profile2.appendingPathComponent("Network", isDirectory: true)
        let leveldbDir = profile2.appendingPathComponent("Local Storage/leveldb", isDirectory: true)
        try fm.createDirectory(at: networkDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: leveldbDir, withIntermediateDirectories: true)

        let localState = #"{"profile":{"last_used":"Profile 2","info_cache":{"Profile 2":{"name":"Personal"}}}}"#
        try Data(localState.utf8).write(to: srcRoot.appendingPathComponent("Local State"))
        try Data("000001.ldb".utf8).write(to: leveldbDir.appendingPathComponent("000001.ldb"))
        try Data("lock".utf8).write(to: leveldbDir.appendingPathComponent("LOCK"))

        let srcCookies = networkDir.appendingPathComponent("Cookies")
        var db: OpaquePointer?
        #expect(sqlite3_open(srcCookies.path, &db) == SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        #expect(sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE cookies(host TEXT, name TEXT); INSERT INTO cookies VALUES('shop.example', 'auth');", nil, nil, nil) == SQLITE_OK)

        let dst = dir.appendingPathComponent("snapshot", isDirectory: true)
        let staleDir = dst.appendingPathComponent("Default", isDirectory: true)
        try fm.createDirectory(at: staleDir, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: staleDir.appendingPathComponent("stale.txt"))

        let product = MacBrowserHost.BrowserProduct(
            key: "chrome",
            displayName: "Google Chrome",
            bundleID: "com.google.chrome",
            executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            appBundlePath: "/Applications/Google Chrome.app",
            supportSubpath: ["Google", "Chrome"],
            isHeadlessShell: false
        )
        let err = MacBrowserHost.snapshotRealProfile(product: product, destination: dst, sourceRootOverride: srcRoot)
        #expect(err == nil)

        #expect(!fm.fileExists(atPath: dst.appendingPathComponent("Default/stale.txt").path))
        #expect(fm.fileExists(atPath: dst.appendingPathComponent("Default/Local Storage/leveldb/000001.ldb").path))
        #expect(!fm.fileExists(atPath: dst.appendingPathComponent("Default/Local Storage/leveldb/LOCK").path))

        let dstStateData = try Data(contentsOf: dst.appendingPathComponent("Local State"))
        let dstState = try #require(try JSONSerialization.jsonObject(with: dstStateData) as? [String: Any])
        let dstProfile = try #require(dstState["profile"] as? [String: Any])
        #expect(dstProfile["last_used"] as? String == "Default")

        let dstCookies = dst.appendingPathComponent("Default/Network/Cookies")
        var verifyDB: OpaquePointer?
        #expect(sqlite3_open_v2(dstCookies.path, &verifyDB, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { if let verifyDB { sqlite3_close(verifyDB) } }
        var stmt: OpaquePointer?
        try #require(sqlite3_prepare_v2(verifyDB, "SELECT host, name FROM cookies", -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        try #require(sqlite3_step(stmt) == SQLITE_ROW)
        #expect(String(cString: sqlite3_column_text(stmt, 0)) == "shop.example")
        #expect(String(cString: sqlite3_column_text(stmt, 1)) == "auth")
    }

    @Test func launchesIsolatedPerProfileRealChromiumWithCleanUserAgentAndCleansUp() async throws {
        guard MacBrowserHost.detectDedicatedBrowser() != nil else {
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hermie-mac-browser-host-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let host = MacBrowserHost(scopeKey: "test-gateway-scope", baseRoot: dir)
        let readyA = await host.ensureBrowser(mode: .dedicated, profileKey: "bot_a")
        #expect(readyA.ok, "Expected bot_a Chromium launch to succeed: \(readyA.error)")
        #expect(!readyA.slotInstanceID.isEmpty)
        let readyB = await host.ensureBrowser(mode: .dedicated, profileKey: "bot_b")
        #expect(readyB.ok, "Expected bot_b Chromium launch to succeed: \(readyB.error)")
        #expect(!readyB.slotInstanceID.isEmpty)
        #expect(readyA.slotInstanceID != readyB.slotInstanceID)

        // Confirm separate profile directories exist on disk for bot_a and bot_b, and descriptor exposes both slots.
        let scoped = MacBrowserHost.scopedDirectory(forScope: "test-gateway-scope", baseRoot: dir)
        #expect(FileManager.default.fileExists(atPath: scoped.appendingPathComponent("dedicated/bot_a").path))
        #expect(FileManager.default.fileExists(atPath: scoped.appendingPathComponent("dedicated/bot_b").path))
        let runningDesc = await host.currentDescriptor(for: .dedicated)
        #expect(runningDesc.slots["bot_a"] == readyA.slotInstanceID)
        #expect(runningDesc.slots["bot_b"] == readyB.slotInstanceID)

        // Stale/mismatched slotInstanceID must be refused (never silently attach to a different process generation).
        let staleOpen = await host.openWebSocket(
            connID: "C-STALE",
            kind: "browser",
            targetID: "",
            mode: .dedicated,
            profileKey: "bot_a",
            slotInstanceID: "wrong-instance-id",
            onMessage: { _ in },
            onClose: { _ in }
        )
        #expect(!staleOpen.ok)

        let received = LockedBox<String>([])
        let opened = await host.openWebSocket(
            connID: "C1",
            kind: "browser",
            targetID: "",
            mode: .dedicated,
            profileKey: "bot_a",
            slotInstanceID: readyA.slotInstanceID,
            onMessage: { text in received.append(text) },
            onClose: { _ in }
        )
        #expect(opened.ok, "Expected loopback WS open to succeed: \(opened.error)")

        // 1. Normal CDP command works and exposes clean non-HeadlessChrome userAgent.
        #expect(await host.sendWebSocket(connID: "C1", text: #"{"id":1,"method":"Browser.getVersion","params":{}}"#))
        for _ in 0..<50 {
            if received.snapshot().contains(where: { $0.contains("\"id\":1") }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let versionReply = try #require(received.snapshot().first { $0.contains("\"id\":1") && $0.contains("\"userAgent\"") })
        let payload = try #require(try JSONSerialization.jsonObject(with: Data(versionReply.utf8)) as? [String: Any])
        let result = try #require(payload["result"] as? [String: Any])
        let userAgent = try #require(result["userAgent"] as? String)
        #expect(!userAgent.contains("HeadlessChrome"))
        #expect(userAgent.contains("Chrome/"))

        // 2. Mac-side CDP security guard blocks file://, view-source:file://, about:version,
        //    DOM.setFileInputFiles & Input.dispatchDragEvent outside Downloads,
        //    Browser.setDownloadBehavior outside Downloads, Target.exposeDevToolsProtocol,
        //    nested Target.sendMessageToTarget, malformed surrogate JSON, and never forwards duplicate file:// keys.
        let blockedCommands: [(Int, String)] = [
            (2, #"{"id":2,"method":"Target.createTarget","params":{"url":"file:///etc/hosts"}}"#),
            (3, #"{"id":3,"method":"Page.navigate","params":{"url":"view-source:file:///etc/hosts"}}"#),
            (4, #"{"id":4,"method":"DOM.setFileInputFiles","params":{"files":["/etc/hosts"],"nodeId":1}}"#),
            (5, #"{"id":5,"method":"Browser.setDownloadBehavior","params":{"behavior":"allow","downloadPath":"/tmp"}}"#),
            (6, #"{"id":6,"method":"Target.exposeDevToolsProtocol","params":{"targetId":"T1"}}"#),
            (7, #"{"id":7,"method":"Target.sendMessageToTarget","params":{"targetId":"T1","message":"{\"id\":70,\"method\":\"Page.navigate\",\"params\":{\"url\":\"file:///etc/hosts\"}}"}}"#),
            (10, #"{"id":10,"method":"Input.dispatchDragEvent","params":{"type":"drop","x":10,"y":10,"data":{"items":[],"files":["/etc/hosts"],"dragOperationsMask":1}}}"#),
            (11, #"{"id":11,"method":"Page.navigate","params":{"url":"about:version"}}"#),
            (14, "{\"id\":14,\"method\":\"Page.navigate\",\"params\":{\"url\":\"file:\u{0301}/../etc/hosts\"}}"),
            (15, "{\"id\":15,\"method\":\"Page.navigate\",\"params\":{\"url\":\"file:\u{200D}/../etc/hosts\"}}"),
            (16, "{\"id\":16,\"method\":\"Page.navigate\",\"params\":{\"url\":\"file:\u{FE0F}/../etc/hosts\"}}"),
        ]
        for (cmdID, frame) in blockedCommands {
            #expect(await host.sendWebSocket(connID: "C1", text: frame))
            let reply = try #require(received.snapshot().first { $0.contains("\"id\":\(cmdID)") })
            #expect(reply.contains("\"error\""), "Expected id=\(cmdID) to be blocked, got: \(reply)")
            #expect(reply.contains("security policy"), "Expected security policy error for id=\(cmdID), got: \(reply)")
        }

        // Invalid lone surrogate fails closed in sanitizeAndGuardCDPFrame (never forwarded to Chromium).
        let allowedDownloadsURL = scoped.appendingPathComponent("dedicated/bot_a/Downloads", isDirectory: true)
        let surrogateFrame = #"{"id":12,"method":"Page.navigate","params":{"url":"file:///etc/hosts","referrer":"\ud800"}}"#
        switch MacBrowserHost.sanitizeAndGuardCDPFrame(text: surrogateFrame, allowedDownloadsDir: allowedDownloadsURL) {
        case .success(let forwarded):
            Issue.record("Expected lone-surrogate frame to fail closed, but got: \(forwarded)")
        case .failure(let blocked):
            #expect(blocked.replyJSON.contains("security policy"))
        }

        // Duplicate `url` keys (safe first, `file:` second): guard either blocks or forwards ONLY re-serialized safe URL (never `file:`).
        let dupKeyFrame = #"{"id":13,"method":"Page.navigate","params":{"url":"https://example.com","url":"file:///etc/hosts"}}"#
        switch MacBrowserHost.sanitizeAndGuardCDPFrame(text: dupKeyFrame, allowedDownloadsDir: allowedDownloadsURL) {
        case .success(let forwarded):
            #expect(!forwarded.contains("file:"))
            #expect(forwarded.contains("https:\\/\\/example.com") || forwarded.contains("https://example.com"))
        case .failure(let blocked):
            #expect(blocked.replyJSON.contains("security policy"))
        }

        // 3. Download behavior pinned INSIDE the isolated profile Downloads directory is permitted,
        //    and normal Target.createTarget("about:blank") still succeeds on real Chromium!
        let allowedDownloads = scoped.appendingPathComponent("dedicated/bot_a/Downloads", isDirectory: true).path
        let allowDownloadCmd = #"{"id":8,"method":"Browser.setDownloadBehavior","params":{"behavior":"allow","downloadPath":"\#(allowedDownloads)"}}"#
        #expect(await host.sendWebSocket(connID: "C1", text: allowDownloadCmd))
        #expect(await host.sendWebSocket(connID: "C1", text: #"{"id":9,"method":"Target.createTarget","params":{"url":"about:blank"}}"#))
        for _ in 0..<50 {
            let snap = received.snapshot()
            if snap.contains(where: { $0.contains("\"id\":8") }) && snap.contains(where: { $0.contains("\"id\":9") }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let reply8 = try #require(received.snapshot().first { $0.contains("\"id\":8") })
        #expect(!reply8.contains("security policy"))
        let reply9 = try #require(received.snapshot().first { $0.contains("\"id\":9") })
        #expect(reply9.contains("\"targetId\""))

        // 4. Unknown connID returns false so relay can notify server with ws_closed.
        #expect(await !host.sendWebSocket(connID: "UNKNOWN", text: "{}"))

        let fakeSnapshotDir = scoped.appendingPathComponent("real-profile", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeSnapshotDir, withIntermediateDirectories: true)
        let cleanupErr = await host.stopBrowser(deleteRealProfileSnapshot: true)
        #expect(cleanupErr == nil)
        #expect(!FileManager.default.fileExists(atPath: fakeSnapshotDir.path))
        let desc = await host.currentDescriptor(for: .dedicated)
        #expect(!desc.running)
        #expect(desc.slots.isEmpty)
    }

    @Test func closeAllWebSocketsRearmsIdleTimerAndReapsSurvivingBrowser() async throws {
        guard MacBrowserHost.detectDedicatedBrowser() != nil else {
            return
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hermie-idle-rearm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let host = MacBrowserHost(scopeKey: "idle-rearm-scope", baseRoot: tmp, idleDuration: .milliseconds(350))
        defer { Task { _ = await host.stopBrowser(deleteRealProfileSnapshot: true) } }

        let ready = await host.ensureBrowser(mode: .dedicated, profileKey: "bot_idle")
        try #require(ready.ok, "Expected Chromium launch to succeed: \(ready.error)")

        // Opening a WebSocket cancels the slot's idle timer.
        let opened = await host.openWebSocket(
            connID: "IDLE-C1",
            kind: "browser",
            targetID: "",
            mode: .dedicated,
            profileKey: "bot_idle",
            slotInstanceID: ready.slotInstanceID,
            onMessage: { _ in },
            onClose: { _ in }
        )
        try #require(opened.ok, "Expected WebSocket open to succeed: \(opened.error)")

        // Bulk socket teardown (e.g. transport drop while preserving Chromium) must rearm the idle timer!
        await host.closeAllWebSockets()
        #expect(await host.currentDescriptor(for: .dedicated).running == true)

        var reaped = false
        for _ in 0..<40 {
            if await host.currentDescriptor(for: .dedicated).running == false {
                reaped = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(reaped, "Expected surviving Chromium process to be reaped after closeAllWebSockets() rearmed its idle timer")
    }

    @Test @MainActor func endToEndLiveWebSocketSiblingPullRealChromiumAndInterruptCleanup() async throws {
        guard MacBrowserHost.detectDedicatedBrowser() != nil else {
            return
        }
        // Locate Tools/fake-gateway.py relative to this test file.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // HermesBotTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // App
            .deletingLastPathComponent() // repo root
        let fakeGateway = repoRoot.appendingPathComponent("Tools/fake-gateway.py")
        let devicePlugin = repoRoot.appendingPathComponent("Device/plugin/mac_browser.py")
        guard FileManager.default.fileExists(atPath: fakeGateway.path),
              FileManager.default.fileExists(atPath: devicePlugin.path) else {
            return
        }

        let port = Int.random(in: 24100...24900)
        let gwProc = Process()
        gwProc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        gwProc.arguments = ["-u", fakeGateway.path, String(port), "browser-paired-mac"]
        gwProc.standardOutput = FileHandle.nullDevice
        gwProc.standardError = FileHandle.nullDevice
        try gwProc.run()
        defer {
            if gwProc.isRunning {
                gwProc.terminate()
                gwProc.waitUntilExit()
            }
        }

        // Wait until fake-gateway responds on /api/status.
        let statusURL = URL(string: "http://127.0.0.1:\(port)/api/status")!
        var ready = false
        for _ in 0..<50 {
            if let (_, resp) = try? await URLSession.shared.data(from: statusURL),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                ready = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(ready, "fake-gateway did not start on port \(port)")

        // Connect a REAL RosterModel + GatewayClient + MacBrowserTransport.gateway (real SiblingPullSocket!)
        let roster = RosterModel()
        let connectErr = await roster.connect(address: "127.0.0.1:\(port)", token: "demo")
        #expect(connectErr == nil, "Expected RosterModel connect to succeed, got \(String(describing: connectErr))")
        try #require(roster.phase == .loaded, "RosterModel failed to load from fake-gateway")

        let transport = try #require(await MacBrowserTransport.gateway(roster))
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("hermie-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let host = MacBrowserHost(scopeKey: transport.scope, baseRoot: tmpDir)
        let relay = MacBrowserRelay()
        let hostID = UUID().uuidString.uppercased()
        var isAwake = true
        let relayTask = Task { @MainActor in
            await relay.run(
                transport: transport,
                hostID: hostID,
                hostName: "E2E Mac Mini",
                waitMs: 8_000,
                pollIdleDelay: .milliseconds(50),
                awake: { isAwake },
                unlocked: { true },
                remoteAccess: { true },
                profile: { .dedicated },
                backend: host
            )
        }
        defer {
            relayTask.cancel()
        }

        // Wait briefly for the sibling socket's 8-second blocking `pull` to be actively in flight on the server!
        try await Task.sleep(for: .milliseconds(350))

        // Load & toggle Settings -> Browser over the PRIMARY GatewayClient socket WHILE the sibling socket
        // is blocked inside an 8-second `pull` — must return immediately (< 2s), proving zero head-of-line blocking!
        let settings = roster.browserSettingsModel()
        let toggleStart = ContinuousClock.now
        await settings.load()
        #expect(settings.supportsMacBrowserRouting)
        await settings.setMacBrowserRouting(true)
        #expect(ContinuousClock.now - toggleStart < .seconds(2))
        #expect(settings.macBrowserRoutingEnabled)
        #expect(settings.macBrowserStatus?.active == true)
        #expect(settings.macBrowserStatus?.activeMac == "E2E Mac Mini")

        // Trigger a real CDP session from the Python server's MacBrowserHub loopback tunnel through
        // our Swift MacBrowserRelay into real local Chromium!
        var probeReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/fixture/mac-browser-e2e")!)
        probeReq.httpMethod = "POST"
        probeReq.setValue("demo", forHTTPHeaderField: "x-hermes-session-token")
        probeReq.httpBody = Data(#"{"profile_key":"e2e_bot"}"#.utf8)
        let (probeData, probeResp) = try await URLSession.shared.data(for: probeReq)
        try #require((probeResp as? HTTPURLResponse)?.statusCode == 200, "E2E probe failed: \(String(decoding: probeData, as: UTF8.self))")
        let probeJSON = try #require(try JSONSerialization.jsonObject(with: probeData) as? [String: Any])
        #expect(probeJSON["ok"] as? Bool == true)
        let routeURL = try #require(probeJSON["route_url"] as? String)
        let ua = try #require(probeJSON["user_agent"] as? String)
        let blockedErr = try #require(probeJSON["blocked_file_error"] as? String)
        let targetID = try #require(probeJSON["created_target_id"] as? String)
        #expect(!ua.contains("HeadlessChrome"))
        #expect(ua.contains("Chrome/"))
        #expect(blockedErr.contains("security policy"))
        #expect(!targetID.isEmpty)
        #expect(probeJSON["confirmed_dead_before_stop"] as? Bool == false)

        // Simulate a transport-only relay restart (LAN <-> Tailscale reconnect) against the SAME
        // MacBrowserHost while a stale `real-profile` folder exists on disk: the running dedicated
        // Chromium process (and its slotInstanceID) MUST survive, while the stale real-profile
        // snapshot directory IS deleted!
        let beforeDesc = await host.currentDescriptor(for: .dedicated)
        let originalSlotInstanceID = try #require(beforeDesc.slots["e2e_bot"])
        let staleSnapshot = MacBrowserHost.scopedDirectory(forScope: transport.scope, baseRoot: tmpDir)
            .appendingPathComponent("real-profile", isDirectory: true)
        try FileManager.default.createDirectory(at: staleSnapshot, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: staleSnapshot.appendingPathComponent("Cookies"))

        relayTask.cancel()
        await relayTask.value

        let reconnectedTask = Task { @MainActor in
            await relay.run(
                transport: transport,
                hostID: hostID,
                hostName: "E2E Mac Mini",
                waitMs: 8_000,
                pollIdleDelay: .milliseconds(50),
                awake: { isAwake },
                unlocked: { true },
                remoteAccess: { true },
                profile: { .dedicated },
                backend: host
            )
        }
        defer { reconnectedTask.cancel() }
        try await Task.sleep(for: .milliseconds(350))

        let afterDesc = await host.currentDescriptor(for: .dedicated)
        #expect(afterDesc.running == true)
        #expect(afterDesc.slots["e2e_bot"] == originalSlotInstanceID, "Transport reconnect must preserve surviving dedicated Chromium instance")
        #expect(!FileManager.default.fileExists(atPath: staleSnapshot.path), "Startup reconciliation must still delete stale real-profile snapshot")

        // Simulate immediate Mac sleep/lock (`interrupt(stopBrowser: true)`) -> primary socket sends
        // immediate offline + stops Chromium + confirms process dead!
        let stopStart = ContinuousClock.now
        isAwake = false
        relay.interrupt(stopBrowser: true, deleteRealProfileSnapshot: false)

        var confirmedDead = false
        for _ in 0..<60 {
            var stReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/fixture/mac-browser-e2e-status")!)
            stReq.httpMethod = "POST"
            stReq.setValue("demo", forHTTPHeaderField: "x-hermes-session-token")
            stReq.httpBody = try JSONSerialization.data(withJSONObject: ["route_url": routeURL])
            if let (d, _) = try? await URLSession.shared.data(for: stReq),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               obj["is_confirmed_dead"] as? Bool == true {
                confirmedDead = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(confirmedDead, "Expected server to confirm Mac Chromium process dead after interrupt(stopBrowser: true)")
        #expect(ContinuousClock.now - stopStart < .seconds(5))

        reconnectedTask.cancel()
        await reconnectedTask.value
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T]

    init(_ initial: [T]) { self.items = initial }
    func append(_ value: T) {
        lock.lock()
        items.append(value)
        lock.unlock()
    }
    func snapshot() -> [T] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}
