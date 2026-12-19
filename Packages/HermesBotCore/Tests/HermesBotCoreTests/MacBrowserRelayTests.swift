import Foundation
import HermesKit
import Network
import Testing
@testable import HermesBotCore

@Suite(.timeLimit(.minutes(1)))
struct MacBrowserRelayTests {
    @Test func utf8ChunkingPreservesMultibyteBoundaries() {
        let payload = String(repeating: "🧭", count: 200_000) // 800,000 UTF-8 bytes
        let chunks = MacBrowserUplinkQueue.splitUTF8(payload, maxBytes: 128 * 1024 + 1)
        #expect(chunks.count > 1)
        for chunk in chunks {
            #expect(chunk.utf8.count <= 128 * 1024 + 1)
        }
        #expect(chunks.joined() == payload)
    }

    @Test func hostNameSanitizationStripsFormatAndControlCharsAndBoundsBytes() {
        // Contains ZWJ (Cf), control chars, and > 120 UTF-8 bytes.
        let messy = "Alex’s Mac\u{200D}Book\u{0007}\n" + String(repeating: "あ", count: 50)
        let clean = MacBrowserRelay.sanitizeHostName(messy)
        #expect(!clean.isEmpty)
        #expect(clean.utf8.count <= 120)
        #expect(!clean.unicodeScalars.contains {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate: return true
            default: return false
            }
        })
        #expect(MacBrowserRelay.sanitizeHostName("   \n\t  ") == "Mac")
    }

    @Test func tunnelURLClassifierDistinguishesHermieTunnelFromManualCDP() {
        #expect(BrowserConfig.isHermieMacTunnelCDPURL("ws://127.0.0.1:54321/devtools/browser/hermie-mac-0123456789abcdef0123456789abcdef"))
        #expect(BrowserConfig.isHermieMacTunnelCDPURL("ws://localhost:9222/devtools/browser/hermie-mac-abcdef"))
        #expect(!BrowserConfig.isHermieMacTunnelCDPURL("ws://127.0.0.1:9222/devtools/browser/manual-guid"))
        #expect(!BrowserConfig.isHermieMacTunnelCDPURL("ws://10.0.0.5:9222/devtools/browser/hermie-mac-0123"))
        #expect(!BrowserConfig.isHermieMacTunnelCDPURL("http://127.0.0.1:9222/devtools/browser/hermie-mac-0123"))
    }

    @Test func uplinkQueuePreservesStrictFIFOOrderUnder500MessageBurst() async throws {
        let recorder = PushRecorder()
        let transport = MacBrowserTransport(scope: "fifo-scope") { params, _ in
            await recorder.handle(params)
        }
        let queue = MacBrowserUplinkQueue(transport: transport, hostID: "11111111-1111-4111-8111-111111111111")
        defer { queue.close() }

        for i in 0..<500 {
            queue.enqueueMessage(connID: "C1", text: "msg-\(i)")
        }
        queue.enqueue(["type": .string("ws_closed"), "conn_id": .string("C1"), "reason": .string("eof")])

        for _ in 0..<200 {
            if await recorder.count() >= 501 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let events = await recorder.events()
        #expect(events.count == 501)
        for i in 0..<500 {
            #expect(events[i]["type"]?.stringValue == "ws_msg")
            #expect(events[i]["data"]?.stringValue == "msg-\(i)")
        }
        #expect(events[500]["type"]?.stringValue == "ws_closed")
    }

    @Test @MainActor func relayInterruptsLongPullImmediatelyOnRevocationAndReconcilesSnapshotAtStartup() async throws {
        let state = MockRelayState(longPollDelayMs: 5_000)
        let backend = MockBrowserBackend()
        let transport = MacBrowserTransport(scope: "interrupt-scope") { params, _ in
            await state.handleRPC(params)
        }

        var isAwake = true
        var isUnlocked = true
        var isRemoteEnabled = true
        let currentProfile: MacBrowserProfile = .dedicated
        var rev = 0

        let relay = MacBrowserRelay()
        let task = Task { @MainActor in
            await relay.run(
                transport: transport,
                hostID: "11111111-1111-4111-8111-111111111111",
                hostName: "Test Mac",
                waitMs: 5_000,
                pollIdleDelay: .milliseconds(20),
                awake: { isAwake },
                unlocked: { isUnlocked },
                remoteAccess: { isRemoteEnabled },
                profile: { currentProfile },
                browserRevision: { rev },
                backend: backend
            )
        }

        // Startup reconciliation should immediately delete any stale real-profile snapshot when profile != .realProfile.
        for _ in 0..<50 {
            let deleted = await backend.deletedRealSnapshots
            let pulls = await state.pullCount()
            if deleted >= 1 && pulls >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await backend.deletedRealSnapshots >= 1)

        // Simulate screen lock mid-5s long poll: interrupt() must cancel immediately (< 500ms), not wait 5s!
        let start = ContinuousClock.now
        isUnlocked = false
        rev += 1
        relay.interrupt(stopBrowser: true, deleteRealProfileSnapshot: false)

        for _ in 0..<50 {
            if await state.offlineCount() >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let elapsed = ContinuousClock.now - start
        #expect(await state.offlineCount() >= 1)
        #expect(elapsed < .seconds(2))

        isAwake = false
        isRemoteEnabled = false
        task.cancel()
        await task.value
    }

    @Test @MainActor func relayBridgesEnsureOpenChunkedSendAndPushFailureTeardown() async throws {
        let state = MockRelayState(longPollDelayMs: 20)
        let backend = MockBrowserBackend()
        let transport = MacBrowserTransport(scope: "test-scope") { params, _ in
            await state.handleRPC(params)
        }

        await state.enqueuePullBatch([
            ["type": .string("ensure_browser"), "req_id": .string("AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"), "profile_key": .string("bot-trips")],
            ["type": .string("open_ws"), "conn_id": .string("BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB"),
             "kind": .string("browser"), "target_id": .string(""), "profile_key": .string("bot-trips")],
            ["type": .string("ws_chunk"), "conn_id": .string("BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB"),
             "data": .string("{\"id\":1,"), "more": .bool(true)],
            ["type": .string("ws_chunk"), "conn_id": .string("BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB"),
             "data": .string("\"method\":\"Ping\"}"), "more": .bool(false)],
        ])

        var isAwake = true
        var isRemoteEnabled = true
        var currentProfile: MacBrowserProfile = .dedicated

        let relay = MacBrowserRelay()
        let task = Task { @MainActor in
            await relay.run(
                transport: transport,
                hostID: "11111111-1111-4111-8111-111111111111",
                hostName: "Test Mac",
                waitMs: 50,
                pollIdleDelay: .milliseconds(20),
                awake: { isAwake },
                remoteAccess: { isRemoteEnabled },
                profile: { currentProfile },
                backend: backend
            )
        }

        for _ in 0..<100 {
            let sentCount = await backend.sentMessages.count
            let pushedCount = await state.pushedEventCount()
            if sentCount >= 1 && pushedCount >= 3 { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let sent = await backend.sentMessages
        #expect(sent == ["BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB:{\"id\":1,\"method\":\"Ping\"}"])
        #expect(await backend.seenProfileKeys.contains("bot-trips"))

        // Inject a fatal push failure -> relay must close local sockets and announce offline immediately!
        await state.setFailPush(true)
        await backend.emitMessage(connID: "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB", text: "trigger-push-fail")
        for _ in 0..<50 {
            let closedAll = await backend.closeAllCount
            let offlines = await state.offlineCount()
            if closedAll >= 1 && offlines >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await backend.closeAllCount >= 1)
        #expect(await state.offlineCount() >= 1)

        isAwake = false
        isRemoteEnabled = false
        currentProfile = .off
        task.cancel()
        await task.value
    }

    @Test @MainActor func browserSettingsModelTogglesPairedMacRoutingAndSurfacesHonestStatus() async throws {
        let mock = PairedMacMockTransport()
        let model = BrowserSettingsModel(transport: mock, isLocalMac: false)
        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.supportsMacBrowserRouting)
        #expect(!model.macBrowserRoutingEnabled)
        #expect(model.settingsSummary == "Bot browser")

        await model.setMacBrowserRouting(true)
        #expect(model.problem == nil)
        #expect(model.macBrowserRoutingEnabled)
        #expect(model.macBrowserStatus?.active == true)
        #expect(model.settingsSummary == "Paired Mac")
        #expect(model.macBrowserSubtitle.contains("Ready on Alex's MacBook Air"))

        await model.setMacBrowserRouting(false)
        #expect(!model.macBrowserRoutingEnabled)
        #expect(model.settingsSummary == "Bot browser")
    }

    @Test @MainActor func relayRecoversDeadUplinkEmitsClosedForUnknownConnAndIsolatesOverlappingRuns() async throws {
        // 1. Dead-uplink recovery after interrupt() mid-ensure_browser + unknown connID emits ws_closed + pull error sends offline.
        let state = MockRelayState(longPollDelayMs: 20)
        let backend = MockBrowserBackend()
        let transport = MacBrowserTransport(scope: "recovery-scope") { params, _ in
            await state.handleRPC(params)
        }

        let relay = MacBrowserRelay()
        await state.enqueuePullBatch([
            ["type": .string("ensure_browser"), "req_id": .string("11111111-1111-4111-8111-111111111111"), "profile_key": .string("p1")],
        ])
        let task = Task { @MainActor in
            await relay.run(
                transport: transport,
                hostID: "11111111-1111-4111-8111-111111111111",
                hostName: "Test Mac",
                waitMs: 50,
                pollIdleDelay: .milliseconds(20),
                awake: { true },
                remoteAccess: { true },
                profile: { .dedicated },
                backend: backend
            )
        }
        // Trigger interrupt() to kill the uplink, then enqueue another ensure_browser + ws_send for unknown connID.
        try await Task.sleep(for: .milliseconds(60))
        relay.interrupt(stopBrowser: false)
        await state.enqueuePullBatch([
            ["type": .string("ensure_browser"), "req_id": .string("22222222-2222-4222-8222-222222222222"), "profile_key": .string("p1")],
            ["type": .string("ws_send"), "conn_id": .string("99999999-9999-4999-8999-999999999999"), "data": .string("ping")],
        ])
        for _ in 0..<100 {
            let pushed = await state.pushedEvents()
            let hasReady2 = pushed.contains { $0["type"]?.stringValue == "browser_ready" && $0["req_id"]?.stringValue == "22222222-2222-4222-8222-222222222222" }
            let hasClosed = pushed.contains { $0["type"]?.stringValue == "ws_closed" && $0["conn_id"]?.stringValue == "99999999-9999-4999-8999-999999999999" }
            if hasReady2 && hasClosed { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let pushed = await state.pushedEvents()
        #expect(pushed.contains { $0["type"]?.stringValue == "browser_ready" && $0["req_id"]?.stringValue == "22222222-2222-4222-8222-222222222222" })
        #expect(pushed.contains { $0["type"]?.stringValue == "ws_closed" && $0["conn_id"]?.stringValue == "99999999-9999-4999-8999-999999999999" })

        // 2. Cancelling run() must cancel an in-flight 5-second long-poll immediately (< 1s) via structured cancellation.
        task.cancel()
        await task.value

        let slowState = MockRelayState(longPollDelayMs: 5_000)
        let slowTransport = MacBrowserTransport(scope: "cancel-scope") { params, _ in
            await slowState.handleRPC(params)
        }
        let slowTask = Task { @MainActor in
            await relay.run(
                transport: slowTransport,
                hostID: "11111111-1111-4111-8111-111111111111",
                hostName: "Test Mac",
                waitMs: 5_000,
                pollIdleDelay: .milliseconds(20),
                awake: { true },
                remoteAccess: { true },
                profile: { .dedicated },
                backend: backend
            )
        }
        for _ in 0..<50 {
            if await slowState.pullCount() >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let cancelStart = ContinuousClock.now
        slowTask.cancel()
        await slowTask.value
        #expect(ContinuousClock.now - cancelStart < .seconds(2))
    }

    @Test @MainActor func relayRestartPreservesDedicatedBrowserInstancesWhileCleaningRealProfileSnapshots() async throws {
        let state = MockRelayState(longPollDelayMs: 50)
        let backend = MockBrowserBackend()
        // Pre-populate a surviving dedicated instance plus a stale real-profile instance/snapshot.
        _ = await backend.ensureBrowser(mode: .dedicated, profileKey: "default")
        _ = await backend.ensureBrowser(mode: .realProfile, profileKey: "shared")

        let transport = MacBrowserTransport(scope: "reconnect-scope") { params, _ in
            await state.handleRPC(params)
        }
        let relay = MacBrowserRelay()

        // First relay run in `.dedicated` mode: startup reconciles real-profile snapshot ONLY,
        // preserving the surviving `.dedicated` Chromium instance.
        let run1 = Task { @MainActor in
            await relay.run(
                transport: transport,
                hostID: "11111111-1111-4111-8111-111111111111",
                hostName: "Test Mac",
                waitMs: 50,
                pollIdleDelay: .milliseconds(20),
                awake: { true },
                remoteAccess: { true },
                profile: { .dedicated },
                backend: backend
            )
        }
        for _ in 0..<50 {
            if await state.pullCount() >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await backend.deletedRealSnapshots == 1)
        #expect(await backend.stopBrowserCalls == 0)
        #expect(await backend.dedicatedRunning == true)
        #expect(await backend.realProfileRunning == false)
        let firstSlots = await state.lastPullSlots()
        #expect(firstSlots["default"] == "mock-inst-default")

        // Simulate a transport-only reconnect (e.g. LAN <-> Tailscale): cancel run1 and start run2
        // against the same MacBrowserHost backend. Dedicated instance MUST survive intact!
        run1.cancel()
        await run1.value

        let state2 = MockRelayState(longPollDelayMs: 50)
        let transport2 = MacBrowserTransport(scope: "reconnect-scope") { params, _ in
            await state2.handleRPC(params)
        }
        let run2 = Task { @MainActor in
            await relay.run(
                transport: transport2,
                hostID: "11111111-1111-4111-8111-111111111111",
                hostName: "Test Mac",
                waitMs: 50,
                pollIdleDelay: .milliseconds(20),
                awake: { true },
                remoteAccess: { true },
                profile: { .dedicated },
                backend: backend
            )
        }
        for _ in 0..<50 {
            if await state2.pullCount() >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await backend.stopBrowserCalls == 0)
        #expect(await backend.dedicatedRunning == true)
        #expect(await backend.deletedRealSnapshots == 2)
        let secondSlots = await state2.lastPullSlots()
        #expect(secondSlots["default"] == "mock-inst-default")

        run2.cancel()
        await run2.value
    }

    @Test @MainActor func macLinkTransportResetPreservesBrowserWhileSignOutStopsIt() {
        let transport = MacHostTransport(scope: "scope-reconnect") { _ in
            .object(["ok": .bool(true)])
        }
        let link = MacLink(transport: transport, remoteAccess: true, persist: { _, _ in })
        var events: [(scope: String?, remoteAccess: Bool, profile: MacBrowserProfile, trigger: MacBrowserPolicyTrigger)] = []
        link.onBrowserPolicyChange = { scope, remoteAccess, profile, trigger in
            events.append((scope, remoteAccess, profile, trigger))
        }

        // Transport-only reset (LAN <-> Tailscale) emits `.transportReset`, preserving surviving browsers.
        link.reset(preserveBrowser: true)
        #expect(events.count == 1)
        #expect(events[0].scope == "scope-reconnect")
        #expect(events[0].trigger == .transportReset)

        // Subsequent sign-out (`forget: true`) still remembers the last scope and emits `.policyChanged` with `.off`.
        link.reset(forget: true)
        #expect(events.count == 2)
        #expect(events[1].scope == "scope-reconnect")
        #expect(events[1].remoteAccess == false)
        #expect(events[1].profile == .off)
        #expect(events[1].trigger == .policyChanged)
    }

    @Test @MainActor func delayedOfflineInterruptCannotStopReplacementRun() async throws {
        // Simulate a sleep/lock interrupt whose network `offline(browserStopped: false)` hangs
        // for 400ms while a replacement relay run takes over immediately and launches Chromium.
        let slowOfflineState = MockRelayState(longPollDelayMs: 50, offlineDelayMs: 400)
        let backend = MockBrowserBackend()
        _ = await backend.ensureBrowser(mode: .dedicated, profileKey: "default")

        let transport1 = MacBrowserTransport(scope: "delayed-stop-scope") { params, _ in
            await slowOfflineState.handleRPC(params)
        }
        let relay = MacBrowserRelay()
        let run1 = Task { @MainActor in
            await relay.run(
                transport: transport1,
                hostID: "11111111-1111-4111-8111-111111111111",
                hostName: "Test Mac",
                waitMs: 50,
                pollIdleDelay: .milliseconds(20),
                awake: { true },
                remoteAccess: { true },
                profile: { .dedicated },
                backend: backend
            )
        }
        for _ in 0..<50 {
            if await slowOfflineState.pullCount() >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        // Trigger destructive interrupt while network `offline` is slow, then immediately replace run1.
        relay.interrupt(stopBrowser: true, deleteRealProfileSnapshot: false)
        run1.cancel()

        let state2 = MockRelayState(longPollDelayMs: 50)
        await state2.enqueuePullBatch([
            ["type": .string("ensure_browser"), "req_id": .string("33333333-3333-4333-8333-333333333333"), "profile_key": .string("resumed")],
        ])
        let transport2 = MacBrowserTransport(scope: "delayed-stop-scope") { params, _ in
            await state2.handleRPC(params)
        }
        let run2 = Task { @MainActor in
            await relay.run(
                transport: transport2,
                hostID: "11111111-1111-4111-8111-111111111111",
                hostName: "Test Mac",
                waitMs: 50,
                pollIdleDelay: .milliseconds(20),
                awake: { true },
                remoteAccess: { true },
                profile: { .dedicated },
                backend: backend
            )
        }

        for _ in 0..<100 {
            let pushed = await state2.pushedEvents()
            if pushed.contains(where: { $0["req_id"]?.stringValue == "33333333-3333-4333-8333-333333333333" }) {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        // Wait past run1's 400ms delayed `offline` call to prove the stale task does NOT stop run2's browser.
        try await Task.sleep(for: .milliseconds(550))
        #expect(await backend.stopBrowserCalls == 1)
        #expect(await backend.dedicatedRunning == true)
        #expect(await slowOfflineState.confirmedStoppedOfflineCount() == 0)

        run2.cancel()
        await run1.value
        await run2.value
    }

    @Test @MainActor func deviceConnectionsPhoneBrowserDefaultsOffPersistsPerScopeAndDisablesOnBackground() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hermie-pbrowser-prefs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let connections = DeviceConnections()
        connections.file = tmp
        connections.store = StubDeviceSourceStore()
        connections.gatewaySupportsPhoneBrowser = true
        connections.phoneBrowserHandler = { _, _ in #"{"ok":true}"# }

        var disableEvents: [(scope: String, closeViews: Bool)] = []
        connections.onPhoneBrowserDisabled = { scope, closeViews in
            disableEvents.append((scope, closeViews))
        }

        // Default must be OFF even when gateway supports phone_browser.
        #expect(connections.phoneBrowserEnabled == false)
        #expect(connections.canAttachPhoneBrowser == false)

        // Enabling persists and activates attachment while foreground (`active == true`).
        connections.setPhoneBrowserEnabled(true)
        connections.recordPhoneBrowserProfile("trips")
        connections.recordPhoneBrowserProfile("default")
        #expect(connections.phoneBrowserEnabled == true)
        #expect(connections.canAttachPhoneBrowser == true)
        #expect(connections.phoneBrowserProfiles == ["default", "trips"])

        // Backgrounding (`active = false`) immediately blocks attachment and notifies engine without closing views.
        connections.active = false
        #expect(connections.canAttachPhoneBrowser == false)
        #expect(disableEvents.count == 1)
        #expect(disableEvents[0].closeViews == false)
        connections.active = true
        #expect(connections.canAttachPhoneBrowser == true)

        // Restoring from the same install-scoped file preserves opt-in & tracked profiles.
        let reloaded = DeviceConnections()
        reloaded.file = tmp
        reloaded.store = StubDeviceSourceStore()
        reloaded.gatewaySupportsPhoneBrowser = true
        reloaded.phoneBrowserHandler = { _, _ in #"{"ok":true}"# }
        reloaded.restore()
        #expect(reloaded.phoneBrowserEnabled == true)
        #expect(reloaded.phoneBrowserProfiles == ["default", "trips"])

        // Partial clear keeps failed profiles for retry; full clear + disable closes live views.
        reloaded.clearPhoneBrowserProfiles(keeping: ["trips"])
        #expect(reloaded.phoneBrowserProfiles == ["trips"])
        reloaded.clearPhoneBrowserProfiles()
        var reloadedClose = false
        reloaded.onPhoneBrowserDisabled = { _, closeViews in reloadedClose = closeViews }
        reloaded.setPhoneBrowserEnabled(false)
        #expect(reloaded.phoneBrowserEnabled == false)
        #expect(reloaded.phoneBrowserProfiles.isEmpty)
        #expect(reloaded.canAttachPhoneBrowser == false)
        #expect(reloadedClose == true)
    }

    @MainActor @Test func offlineAndOnlineSignOutWipesOnlyDepartingGatewayAndStripsOnPartialFailure() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hermie-signout-scope-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileA_LAN = dir.appendingPathComponent("gateway-A-lan")
        let fileA_TS = dir.appendingPathComponent("gateway-A-ts")
        let fileA_Token = dir.appendingPathComponent("gateway-A-token")
        let fileA_MissingAcc = dir.appendingPathComponent("gateway-A-missing-acc")
        let fileB = dir.appendingPathComponent("gateway-B")

        let scopeA1 = UUID().uuidString
        let scopeA2 = UUID().uuidString
        let scopeATok = UUID().uuidString
        let scopeAMiss = UUID().uuidString
        let scopeB = UUID().uuidString

        let makeConn: (URL, String, String, String?, [String]) -> DeviceConnections = { file, scope, install, account, profiles in
            let c = DeviceConnections()
            c.file = file
            c.store = StubDeviceSourceStore()
            c.scopeKey = scope
            c.gatewayInstallID = install
            c.gatewayAccount = account
            c.choices = [.calendar: true]
            c.finishedSetup = true
            c.phoneBrowserEnabled = true
            c.phoneBrowserProfiles = Set(profiles)
            #expect(c.persist())
            return c
        }

        _ = makeConn(fileA_LAN, scopeA1, "install-A", "alice", ["default", "work"])
        _ = makeConn(fileA_TS, scopeA2, "install-A", "alice", ["default"])
        // Distinct token account & nil-account files on the SAME installID MUST NOT be wiped by alice's sign-out!
        _ = makeConn(fileA_Token, scopeATok, "install-A", "Token account", ["default"])
        _ = makeConn(fileA_MissingAcc, scopeAMiss, "install-A", nil, ["default"])
        _ = makeConn(fileB, scopeB, "install-B", "bob", ["default", "personal"])

        // 1. Offline sign-out for Gateway A (deviceConnections == nil, identity remembered in GatewayStore):
        //    must wipe BOTH LAN and Tailscale records for (install-A, alice), strip grants BEFORE awaiting
        //    the clear hook, and leave Token account, nil-account, and Gateway B files untouched!
        let suite = "hermie.test.signout.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = GatewayStore(suite: suite, service: "test-\(UUID().uuidString)")
        store.setDeviceAccessIdentity(key: "gateway-A-lan", installID: "install-A", account: "alice")

        let roster = RosterModel(store: store, readsEnvironment: false, findHermes: { nil })
        roster.deviceAccessFolder = dir
        var cleared: [(String, [String])] = []
        var strippedBeforeWipe = false
        roster.onClearPhoneBrowserData = { scope, profiles in
            // Verify grants are ALREADY stripped on disk before the async WebKit wipe even begins!
            if scope == scopeA1 {
                let probe = DeviceConnections()
                probe.file = fileA_LAN
                probe.restore()
                strippedBeforeWipe = probe.choices.isEmpty && !probe.finishedSetup && !probe.phoneBrowserEnabled
            }
            cleared.append((scope, profiles.sorted()))
            return []
        }

        await roster.signOut()

        #expect(strippedBeforeWipe)
        let clearedScopes = Set(cleared.map(\.0))
        #expect(clearedScopes == Set([scopeA1, scopeA2]))
        #expect(!FileManager.default.fileExists(atPath: fileA_LAN.path))
        #expect(!FileManager.default.fileExists(atPath: fileA_TS.path))
        // Same-install Token account, nil-account, and Gateway B MUST remain completely intact!
        #expect(FileManager.default.fileExists(atPath: fileA_Token.path))
        #expect(FileManager.default.fileExists(atPath: fileA_MissingAcc.path))
        #expect(FileManager.default.fileExists(atPath: fileB.path))
        let recB = try #require(DeviceConnections.readPersistedBrowserRecord(from: fileB))
        #expect(recB.scopeKey == scopeB)
        #expect(Set(recB.profiles) == Set(["default", "personal"]))

        // 2. Partial wipe failure on sign-out strips device choices/writes, marks pendingBrowserWipe,
        //    and ensures `restore()` rotates to a brand-new `scopeKey` (never reopening old cookies)
        //    while queuing ONLY the retired failed profiles in `pendingBrowserWipes`.
        let fileC = dir.appendingPathComponent("gateway-C")
        let scopeC = UUID().uuidString
        let connC = makeConn(fileC, scopeC, "install-C", "carol", ["default", "trips"])
        let roster2 = RosterModel(store: store, readsEnvironment: false, findHermes: { nil })
        roster2.deviceConnections = connC
        roster2.deviceAccessFolder = dir
        roster2.onClearPhoneBrowserData = { _, _ in ["trips"] }

        await roster2.signOut()

        #expect(FileManager.default.fileExists(atPath: fileC.path))
        let stripped = DeviceConnections()
        stripped.file = fileC
        stripped.restore()
        #expect(stripped.scopeKey != scopeC)
        #expect(stripped.phoneBrowserEnabled == false)
        #expect(stripped.phoneBrowserProfiles.isEmpty)
        #expect(stripped.pendingBrowserWipes == [DeviceConnections.PendingBrowserWipe(scopeKey: scopeC, profiles: ["trips"])])
        #expect(stripped.choices.isEmpty)
        #expect(stripped.finishedSetup == false)
        // Gateway B is STILL untouched!
        #expect(FileManager.default.fileExists(atPath: fileB.path))

        // 2b. rotatePhoneBrowserScope() immediately mints a fresh scopeKey on disk and tracks the retired one.
        let fileRot = dir.appendingPathComponent("gateway-rot")
        let scopeRot = UUID().uuidString
        let connRot = makeConn(fileRot, scopeRot, "install-R", "dana", ["default", "news"])
        var disabledScope: String?
        connRot.onPhoneBrowserDisabled = { s, close in if close { disabledScope = s } }
        let retired = connRot.rotatePhoneBrowserScope()
        #expect(retired.oldScopeKey == scopeRot)
        #expect(retired.oldProfiles == ["default", "news"])
        #expect(connRot.scopeKey != scopeRot)
        #expect(connRot.phoneBrowserProfiles.isEmpty)
        #expect(disabledScope == scopeRot)
        #expect(connRot.pendingBrowserWipes == [DeviceConnections.PendingBrowserWipe(scopeKey: scopeRot, profiles: ["default", "news"])])
        connRot.finishPendingBrowserWipe(scopeKey: scopeRot, remainingProfiles: [])
        #expect(connRot.pendingBrowserWipes.isEmpty)

        // 2c. If rotatePhoneBrowserScope() cannot write to disk (e.g. unwritable directory),
        //     persistRevocation() removes the old file or fails closed instead of leaving the old scope restorable.
        let unwritableDir = dir.appendingPathComponent("ro-dir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: unwritableDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unwritableDir.path)
            try? FileManager.default.removeItem(at: unwritableDir)
        }
        let fileRO = unwritableDir.appendingPathComponent("gateway-ro")
        let scopeRO = UUID().uuidString
        let connRO = makeConn(fileRO, scopeRO, "install-RO", "frank", ["default"])
        // Replace fileRO with a directory at the same path so atomic overwrite fails while removeItem succeeds.
        try FileManager.default.removeItem(at: fileRO)
        try FileManager.default.createDirectory(at: fileRO, withIntermediateDirectories: true)
        _ = connRO.rotatePhoneBrowserScope()
        #expect(connRO.scopeKey != scopeRO)
        #expect(!FileManager.default.fileExists(atPath: fileRO.path))

        // 3. Sign-out with an unresponsive gateway listener AND a plain-HTTP unresolvable hostname
        //    NEVER stalls on a 30s `install()` RPC or DNS `getaddrinfo`.
        let fileDNS = dir.appendingPathComponent("gateway-dns-key")
        let scopeDNS = UUID().uuidString
        _ = makeConn(fileDNS, scopeDNS, "install-DNS", "eve", ["default"])
        store.setDeviceAccessIdentity(key: "gateway-dns-key", installID: "install-DNS", account: "eve")
        let rosterDNS = RosterModel(
            gateway: (address: "http://unresolvable-hermie-signout-test.invalid:9123", token: "tok"),
            store: store,
            readsEnvironment: false,
            findHermes: { nil }
        )
        rosterDNS.deviceAccessFolder = dir
        var wipedDNSScopes: [String] = []
        rosterDNS.onClearPhoneBrowserData = { s, _ in wipedDNSScopes.append(s); return [] }
        let dnsLoadTask = Task { await rosterDNS.load() }
        try await Task.sleep(for: .milliseconds(100))
        let dnsStart = ContinuousClock.now
        await rosterDNS.signOut()
        let dnsElapsed = ContinuousClock.now - dnsStart
        dnsLoadTask.cancel()
        #expect(dnsElapsed < .seconds(2), "signOut stalled on DNS for plain-HTTP hostname: \(dnsElapsed)")
        #expect(wipedDNSScopes == [scopeDNS])
        #expect(!FileManager.default.fileExists(atPath: fileDNS.path))

        let listener = try NWListener(using: .tcp, on: .any)
        final class HeldBox: @unchecked Sendable {
            let lock = NSLock()
            var conns: [NWConnection] = []
            var resumed = false
            func claim() -> Bool { lock.withLock { if resumed { return false }; resumed = true; return true } }
            func add(_ c: NWConnection) { lock.withLock { conns.append(c) } }
            func closeAll() { lock.withLock { for c in conns { c.cancel() }; conns.removeAll() } }
        }
        let held = HeldBox()
        listener.newConnectionHandler = { conn in
            conn.start(queue: .global(qos: .userInitiated))
            held.add(conn)
        }
        let hangingPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard held.claim() else { return }
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    guard held.claim() else { return }
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
        }
        defer {
            held.closeAll()
            listener.cancel()
        }

        let roster3 = RosterModel(
            gateway: (address: "http://127.0.0.1:\(hangingPort)", token: "tok"),
            store: store,
            readsEnvironment: false,
            findHermes: { nil }
        )
        roster3.deviceAccessFolder = dir
        let loadTask = Task { await roster3.load() }
        try await Task.sleep(for: .milliseconds(150))
        let start = ContinuousClock.now
        await roster3.signOut()
        let signOutElapsed = ContinuousClock.now - start
        loadTask.cancel()
        #expect(signOutElapsed < .seconds(3), "signOut stalled on unresponsive gateway: \(signOutElapsed)")
    }

    @MainActor @Test func phoneBrowserToolReturnsStructuredFallbackWhenBackgroundedBeforeExecution() async throws {
        let sources = DeviceConnections()
        sources.store = StubDeviceSourceStore()
        sources.active = true
        sources.phoneBrowserEnabled = true
        sources.gatewaySupportsPhoneBrowser = true
        sources.phoneBrowserHandler = { _, _ in #"{"ok":true}"# }

        let endpoint = try #require(GatewayEndpoint("http://127.0.0.1:9"))
        let client = GatewayClient(endpoint: endpoint, credential: .token("tok"))
        let maybeTool = sources.phoneBrowserTool(client: client, current: { true })
        let tool = try #require(maybeTool)

        // Background the app before the handler executes -> MUST return structured dispatched:false + fallback:server (NOT nil!).
        sources.active = false
        let req = PhoneBrowserRequest(action: "navigate", url: "https://example.com", sessionID: "s1", profile: "default", call: UUID())
        let answer = try #require(await tool.execute(req))
        let obj = try JSONSerialization.jsonObject(with: Data(answer.utf8)) as? [String: Any]
        #expect(obj?["ok"] as? Bool == false)
        #expect(obj?["dispatched"] as? Bool == false)
        #expect(obj?["fallback"] as? String == "server")
    }
}

@MainActor
private final class StubDeviceSourceStore: DeviceSourceStore {
    func permission(_ source: DeviceConnections.Source) -> DeviceConnections.Permission { .unknown }
    func request(_ source: DeviceConnections.Source) async {}
    func perform(_ action: DeviceAction, valid: @escaping @MainActor @Sendable () -> Bool) async -> DeviceOutcome { .unavailable }
    func undo(_ token: String, valid: @escaping @MainActor @Sendable () -> Bool) async -> Bool { false }
}

private actor PushRecorder {
    private var list: [[String: JSONValue]] = []

    func handle(_ params: [String: JSONValue]) -> JSONValue {
        if case .array(let items)? = params["events"] {
            for item in items {
                if case .object(let obj) = item { list.append(obj) }
            }
        }
        return .object(["ok": .bool(true)])
    }

    func count() -> Int { list.count }
    func events() -> [[String: JSONValue]] { list }
}

private actor MockRelayState {
    private let longPollDelayMs: Int
    private let offlineDelayMs: Int
    private var pullBatches: [[[String: JSONValue]]] = []
    private var pushed: [[String: JSONValue]] = []
    private var pulls = 0
    private var offlines = 0
    private var confirmedStoppedOfflines = 0
    private var failPush = false
    private var lastSlots: [String: String] = [:]

    init(longPollDelayMs: Int, offlineDelayMs: Int = 0) {
        self.longPollDelayMs = longPollDelayMs
        self.offlineDelayMs = offlineDelayMs
    }

    func enqueuePullBatch(_ batch: [[String: JSONValue]]) {
        pullBatches.append(batch)
    }

    func setFailPush(_ fail: Bool) { failPush = fail }
    func pullCount() -> Int { pulls }
    func lastPullSlots() -> [String: String] { lastSlots }
    func pushedEventCount() -> Int { pushed.count }
    func pushedEvents() -> [[String: JSONValue]] { pushed }
    func offlineCount() -> Int { offlines }
    func confirmedStoppedOfflineCount() -> Int { confirmedStoppedOfflines }

    func handleRPC(_ params: [String: JSONValue]) async -> JSONValue {
        let action = params["action"]?.stringValue ?? ""
        switch action {
        case "pull":
            pulls += 1
            if case .object(let slotObj)? = params["slots"] {
                var parsed: [String: String] = [:]
                for (k, v) in slotObj {
                    if let s = v.stringValue { parsed[k] = s }
                }
                lastSlots = parsed
            } else {
                lastSlots = [:]
            }
            let batch = pullBatches.isEmpty ? [] : pullBatches.removeFirst()
            if batch.isEmpty {
                try? await Task.sleep(for: .milliseconds(longPollDelayMs))
            }
            return .object([
                "ok": .bool(true),
                "enabled": .bool(true),
                "events": .array(batch.map { .object($0) }),
            ])
        case "push":
            if failPush {
                return .object(["ok": .bool(false)])
            }
            if case .array(let items)? = params["events"] {
                for item in items {
                    if case .object(let obj) = item { pushed.append(obj) }
                }
            }
            return .object(["ok": .bool(true)])
        case "offline":
            if offlineDelayMs > 0 {
                try? await Task.sleep(for: .milliseconds(offlineDelayMs))
            }
            offlines += 1
            if params["browser_stopped"]?.boolValue == true {
                confirmedStoppedOfflines += 1
            }
            return .object(["ok": .bool(true)])
        default:
            return .object(["ok": .bool(false)])
        }
    }
}

private actor MockBrowserBackend: MacBrowserBackend {
    var running: Bool { dedicatedRunning || realProfileRunning }
    var dedicatedRunning = false
    var realProfileRunning = false
    var sentMessages: [String] = []
    var seenProfileKeys: [String] = []
    var deletedRealSnapshots = 0
    var stopBrowserCalls = 0
    var closeAllCount = 0
    private var messageHandlers: [String: @Sendable (String) -> Void] = [:]

    func currentDescriptor(for mode: MacBrowserProfile) async -> MacBrowserDescriptor {
        let isModeRunning = (mode == .realProfile) ? realProfileRunning : dedicatedRunning
        let slotMap: [String: String] = isModeRunning ? Dictionary(uniqueKeysWithValues: Set(seenProfileKeys.filter {
            mode == .realProfile ? $0 == "shared" : $0 != "shared"
        }).map { ($0, "mock-inst-\($0)") }) : [:]
        return MacBrowserDescriptor(browserName: "Mock Chrome", running: isModeRunning, available: true, slots: slotMap)
    }

    func ensureBrowser(mode: MacBrowserProfile, profileKey: String) async -> MacBrowserReadyResult {
        if mode == .realProfile {
            realProfileRunning = true
        } else {
            dedicatedRunning = true
        }
        seenProfileKeys.append(profileKey)
        return MacBrowserReadyResult(ok: true, browserName: "Mock Chrome", mode: mode, slotInstanceID: "mock-inst-\(profileKey)")
    }

    func stopBrowser(deleteRealProfileSnapshot: Bool) async -> String? {
        stopBrowserCalls += 1
        dedicatedRunning = false
        realProfileRunning = false
        if deleteRealProfileSnapshot { deletedRealSnapshots += 1 }
        return nil
    }

    func stopRealProfileOnlyAndDeleteSnapshot() async -> String? {
        realProfileRunning = false
        deletedRealSnapshots += 1
        return nil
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
        seenProfileKeys.append(profileKey)
        messageHandlers[connID] = onMessage
        return (true, "")
    }

    func sendWebSocket(connID: String, text: String) async -> Bool {
        guard let handler = messageHandlers[connID] else { return false }
        sentMessages.append("\(connID):\(text)")
        handler("ACK:" + text)
        return true
    }

    func emitMessage(connID: String, text: String) {
        messageHandlers[connID]?(text)
    }

    func closeWebSocket(connID: String) async {
        messageHandlers.removeValue(forKey: connID)
    }

    func closeAllWebSockets() async {
        closeAllCount += 1
        messageHandlers.removeAll()
    }
}

private final class PairedMacMockTransport: BrowserSettingsTransport, @unchecked Sendable {
    var enabled = false

    func browserEnvironment(profile: String?) async throws -> BrowserEnvironment {
        BrowserEnvironment(
            config: BrowserConfig(headed: true, botDesktopAutoStart: true),
            desktop: BotDesktopStatus(supported: true, installed: true, running: true),
            profiles: ["default"],
            macBrowser: MacBrowserRoutingStatus(
                enabled: enabled,
                active: enabled,
                activeMac: enabled ? "Alex's MacBook Air" : nil,
                activeMode: enabled ? "dedicated" : nil,
                activeRunning: false,
                macs: [MacBrowserHostInfo(id: "m1", name: "Alex's MacBook Air", mode: "dedicated", browserName: "Chrome", running: false, available: true)]
            )
        )
    }

    func saveBrowserConfig(_ patch: BrowserConfigPatch, profile: String?) async throws {}
    func disconnectBrowserCDP(profile: String?) async throws {}
    func startBotDesktop(profile: String?) async throws -> BotDesktopStatus {
        BotDesktopStatus(supported: true, installed: true, running: true)
    }
    func stopBotDesktop(profile: String?) async throws -> BotDesktopStatus {
        BotDesktopStatus(supported: true, installed: true, running: false)
    }
    func installBotDesktop(
        profile: String?,
        timeout: Duration,
        askSudoPassword: @escaping @Sendable () async -> String?,
        onLog: @escaping @Sendable (String) -> Void
    ) async throws -> BotDesktopInstallResult {
        BotDesktopInstallResult(exitCode: 0)
    }
    func gatewayInstallID() async -> String? { "install-remote-1" }
    func gatewayIsRunning() async -> Bool? { true }
    func restartGateway() async throws {}
    func gatewayRestart() async throws -> GatewayClient.Restart { .done }

    func setMacBrowserEnabled(_ enabled: Bool) async throws -> MacBrowserRoutingStatus {
        self.enabled = enabled
        return MacBrowserRoutingStatus(
            enabled: enabled,
            active: enabled,
            activeMac: enabled ? "Alex's MacBook Air" : nil,
            activeMode: enabled ? "dedicated" : nil,
            activeRunning: false,
            macs: [MacBrowserHostInfo(id: "m1", name: "Alex's MacBook Air", mode: "dedicated", browserName: "Chrome", running: false, available: true)]
        )
    }
}
