import Foundation
import HermesKit
import Testing
@testable import HermesBotCore
import PretendGateway

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct BrowserSettingsModelTests {
    @Test func recommendsMacBrowserAppliesAcrossProfilesAndUsesSafeProfileDir() async throws {
        let pretend = try await Pretend(whenBusy: "browser-mac")
        defer { withExtendedLifetime(pretend) {} }

        let client = GatewayClient(endpoint: try #require(GatewayEndpoint(pretend.address)), token: "demo")
        await client.connect()
        defer { Task { await client.disconnect() } }

        let model = BrowserSettingsModel(transport: client, isLocalMac: true)
        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.hostKind == .macOrDesktop)
        #expect(model.currentMode == .headless)
        #expect(model.recommendedMode == .realProfile)
        #expect(model.needsRecommendedSetup)
        #expect(model.settingsSummary == "Set up")

        await model.selectMode(.realProfile)
        #expect(model.problem == nil)
        #expect(model.currentMode == .realProfile)
        #expect(!model.needsRecommendedSetup)
        #expect(model.settingsSummary == "Mac browser")
        let tripsEnv = try await client.browserEnvironment(profile: "trips")
        #expect(tripsEnv.config.useRealProfile == true)

        await model.selectMode(.dedicated)
        #expect(model.currentMode == .dedicated)
        // Must NEVER use Hermes's reserved `browser-profile` folder (which Hermes deletes on consent revocation).
        #expect(model.environment?.config.userDataDir == "hermie-browser")
        #expect(model.environment?.config.userDataDir != "browser-profile")
        #expect(model.settingsSummary == "Dedicated")
    }

    @Test func preservesDistinctPerProfilePathsAndCustomBotOverrides() async throws {
        let mock = MockBrowserTransport(profiles: [
            "default": BrowserEnvironment(
                config: BrowserConfig(userDataDir: "/data/main"),
                desktop: BotDesktopStatus(supported: false, installed: false),
                profiles: ["default", "trips", "custombot"]
            ),
            "trips": BrowserEnvironment(
                config: BrowserConfig(userDataDir: "/data/trips"),
                desktop: BotDesktopStatus(supported: false, installed: false),
                profiles: ["default", "trips", "custombot"]
            ),
            "custombot": BrowserEnvironment(
                config: BrowserConfig(cdpURL: "http://127.0.0.1:9222"),
                desktop: BotDesktopStatus(supported: false, installed: false),
                profiles: ["default", "trips", "custombot"]
            ),
        ])
        let model = BrowserSettingsModel(transport: mock)
        await model.load()

        // Moving through Fresh Headless clears paths, then Dedicated sets the safe `hermie-browser` dir while skipping custombot's CDP.
        await model.selectMode(.headless)
        await model.selectMode(.dedicated)
        #expect(mock.profiles["default"]?.config.userDataDir == "hermie-browser")
        #expect(mock.profiles["default"]?.config.cloudProvider == "local")
        #expect(mock.profiles["trips"]?.config.userDataDir == "hermie-browser")
        #expect(mock.profiles["custombot"]?.config.cdpURL == "http://127.0.0.1:9222")

        // With distinct custom absolute paths already set, switching to Persistent Headless must NEVER copy default's path to trips,
        // and parked bots listed in targetProfiles() must NEVER be mutated.
        mock.profiles["default"] = BrowserEnvironment(
            config: BrowserConfig(headed: true, userDataDir: "/data/main"),
            desktop: BotDesktopStatus(supported: true, installed: true),
            profiles: ["default", "trips"],
            parkedProfiles: ["parkedbot"]
        )
        mock.profiles["trips"] = BrowserEnvironment(
            config: BrowserConfig(headed: true, userDataDir: "/data/trips"),
            desktop: BotDesktopStatus(supported: true, installed: true),
            profiles: ["default", "trips"],
            parkedProfiles: ["parkedbot"]
        )
        mock.profiles["parkedbot"] = BrowserEnvironment(
            config: BrowserConfig(useRealProfile: false, userDataDir: "/data/parked"),
            desktop: BotDesktopStatus(supported: true, installed: true),
            profiles: ["default", "trips"],
            parkedProfiles: ["parkedbot"]
        )
        let rosterModel = BrowserSettingsModel(transport: mock, targetProfiles: { ["default", "trips", "parkedbot"] })
        await rosterModel.load()
        await rosterModel.selectMode(.persistentHeadless)
        #expect(mock.profiles["default"]?.config.userDataDir == "/data/main")
        #expect(mock.profiles["trips"]?.config.userDataDir == "/data/trips")
        #expect(mock.profiles["parkedbot"]?.config.userDataDir == "/data/parked")
        #expect(mock.profiles["parkedbot"]?.config.cloudProvider == "")
    }

    @Test func enablesLinuxBotBrowserRequestsRestartClearsOnRevertAndStopsScreenOnHeadless() async throws {
        let pretend = try await Pretend(whenBusy: "browser-linux-ready")
        defer { withExtendedLifetime(pretend) {} }

        let client = GatewayClient(endpoint: try #require(GatewayEndpoint(pretend.address)), token: "demo")
        await client.connect()
        defer { Task { await client.disconnect() } }

        let model = BrowserSettingsModel(
            transport: client,
            restartDelays: Array(repeating: .milliseconds(250), count: 15)
        )
        await model.load()

        #expect(model.hostKind == .linuxReady)
        #expect(model.recommendedMode == .botBrowser)
        #expect(model.needsRecommendedSetup)
        #expect(!model.isDesktopRunning)

        await model.selectMode(.botBrowser)
        #expect(model.problem == nil)
        #expect(model.currentMode == .botBrowser)
        #expect(model.environment?.config.headed == true)
        #expect(model.environment?.config.botDesktopAutoStart == true)
        #expect(model.isDesktopRunning)
        #expect(model.needsRestart)
        #expect(model.settingsSummary == "Bot browser")

        // Returning to Fresh Headless before restarting clears needsRestart AND stops the screen.
        await model.selectMode(.headless)
        #expect(model.currentMode == .headless)
        #expect(!model.isDesktopRunning)
        #expect(!model.needsRestart)

        // Switching back to Bot Browser and restarting clears needsRestart cleanly.
        await model.selectMode(.botBrowser)
        #expect(model.needsRestart)
        await model.restart()
        #expect(!model.needsRestart)
        #expect(model.problem == nil)
    }

    @Test func restartClearsNeedsRestartEvenWhenTransportRecoversMidRestart() async throws {
        final class Slot: @unchecked Sendable {
            var current: MockBrowserTransport
            init(_ transport: MockBrowserTransport) { self.current = transport }
        }
        let slot = Slot(MockBrowserTransport(profiles: [
            "default": BrowserEnvironment(
                config: BrowserConfig(headed: false),
                desktop: BotDesktopStatus(supported: true, installed: true),
                gatewayRunning: true
            )
        ]))
        let model = BrowserSettingsModel(
            transportProvider: { slot.current },
            restartDelays: [.milliseconds(20), .milliseconds(20)]
        )
        await model.load()
        await model.selectMode(.botBrowser)
        #expect(model.needsRestart)

        // Swap the underlying transport mid-restart (simulating RosterModel reconnect recovery).
        let recovered = MockBrowserTransport(profiles: slot.current.profiles)
        let restartTask = Task { await model.restart() }
        try await Task.sleep(for: .milliseconds(10))
        slot.current = recovered
        await restartTask.value

        #expect(!model.needsRestart)
        #expect(!model.isRestarting)
        #expect(model.problem == nil)
    }

    @Test func classifiesSandboxMissingDesktopAsSandboxEvenWhenInstalledIsTrue() async throws {
        let pretend = try await Pretend(whenBusy: "browser-sandbox-missing")
        defer { withExtendedLifetime(pretend) {} }

        let client = GatewayClient(endpoint: try #require(GatewayEndpoint(pretend.address)), token: "demo")
        await client.connect()
        defer { Task { await client.disconnect() } }

        let model = BrowserSettingsModel(transport: client)
        await model.load()

        #expect(model.environment?.desktop?.installed == true)
        #expect(model.isTerminalSandbox)
        #expect(model.hostKind == .linuxTerminalSandbox)
        #expect(model.desktopBlocker?.contains("hermes-sandbox:desktop") == true)
    }

    @Test func detectsDockerContainerUpfrontAndAllowsPersistentHeadlessMeanwhile() async throws {
        let pretend = try await Pretend(whenBusy: "browser-docker")
        defer { withExtendedLifetime(pretend) {} }

        let client = GatewayClient(endpoint: try #require(GatewayEndpoint(pretend.address)), token: "demo")
        await client.connect()
        defer { Task { await client.disconnect() } }

        let model = BrowserSettingsModel(transport: client)
        await model.load()

        #expect(model.hostKind == .linuxContainerNeedsImage)
        #expect(model.needsRecommendedSetup)
        #expect(model.settingsSummary == "Set up")

        await model.selectMode(.persistentHeadless)
        #expect(model.currentMode == .persistentHeadless)
        #expect(model.environment?.config.userDataDir == "hermie-browser")
        #expect(!model.needsRecommendedSetup)
        #expect(model.settingsSummary == "Persistent")
    }

    @Test func bareMetalLinuxInstallAsksSudoThenEnablesBotBrowserAndNeverMutatesOnCancelOrFail() async throws {
        let pretend = try await Pretend(whenBusy: "browser-linux-install")
        defer { withExtendedLifetime(pretend) {} }

        let client = GatewayClient(endpoint: try #require(GatewayEndpoint(pretend.address)), token: "demo")
        await client.connect()
        defer { Task { await client.disconnect() } }

        let model = BrowserSettingsModel(transport: client)
        model.setViewVisible(true)
        await model.load()
        #expect(model.hostKind == .linuxNeedsPackages)

        let installTask = Task { await model.installAndEnableBotBrowser() }
        for _ in 0..<100 where !model.isAskingSudoPassword {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.isAskingSudoPassword)
        model.submitSudoPassword("pretend-secret-value")
        await installTask.value

        #expect(model.problem == nil)
        #expect(!model.isAskingSudoPassword)
        #expect(model.hostKind == .linuxReady)
        #expect(model.currentMode == .botBrowser)
        #expect(model.isDesktopRunning)
        #expect(model.needsRestart)
        #expect(model.settingsSummary == "Bot browser")

        // Failing install preserves error and never mutates other bots' config.
        let pretendFail = try await Pretend(whenBusy: "browser-linux-install-fail")
        defer { withExtendedLifetime(pretendFail) {} }
        let clientFail = GatewayClient(endpoint: try #require(GatewayEndpoint(pretendFail.address)), token: "demo")
        await clientFail.connect()
        defer { Task { await clientFail.disconnect() } }
        try await clientFail.saveBrowserConfig(BrowserConfigPatch(useRealProfile: true, userDataDir: "/data/trips"), profile: "trips")

        let failModel = BrowserSettingsModel(transport: clientFail)
        failModel.setViewVisible(true)
        await failModel.load()
        let failTask = Task { await failModel.installAndEnableBotBrowser() }
        for _ in 0..<100 where !failModel.isAskingSudoPassword {
            try await Task.sleep(for: .milliseconds(20))
        }
        failModel.submitSudoPassword("pretend-secret-value")
        await failTask.value
        #expect(failModel.problem?.contains("Unable to locate package") == true)
        let tripsAfterFail = try await clientFail.browserEnvironment(profile: "trips")
        #expect(tripsAfterFail.config.useRealProfile == true)
        #expect(tripsAfterFail.config.userDataDir == "/data/trips")

        // Cancelling sudo preserves cancellation message and leaves default & trips untouched.
        let pretendCancel = try await Pretend(whenBusy: "browser-linux-install")
        defer { withExtendedLifetime(pretendCancel) {} }
        let clientCancel = GatewayClient(endpoint: try #require(GatewayEndpoint(pretendCancel.address)), token: "demo")
        await clientCancel.connect()
        defer { Task { await clientCancel.disconnect() } }
        try await clientCancel.saveBrowserConfig(BrowserConfigPatch(useRealProfile: true, userDataDir: "/data/trips"), profile: "trips")

        let cancelModel = BrowserSettingsModel(transport: clientCancel)
        cancelModel.setViewVisible(true)
        await cancelModel.load()
        let cancelTask = Task { await cancelModel.installAndEnableBotBrowser() }
        for _ in 0..<100 where !cancelModel.isAskingSudoPassword {
            try await Task.sleep(for: .milliseconds(20))
        }
        cancelModel.cancelPendingSudo()
        await cancelTask.value
        #expect(cancelModel.problem == "Installation cancelled.")
        let tripsAfterCancel = try await clientCancel.browserEnvironment(profile: "trips")
        #expect(tripsAfterCancel.config.useRealProfile == true)
        #expect(tripsAfterCancel.config.userDataDir == "/data/trips")
    }

    @Test func handlesLocalCloudProviderReadOnlyGateLightpandaAndExitingCloudOrCDP() async throws {
        // `cloud_provider: "local"` is NOT cloud — normal mode picker remains available.
        let localCloud = MockBrowserTransport(profiles: [
            "default": BrowserEnvironment(
                config: BrowserConfig(engine: "lightpanda", cloudProvider: "local"),
                desktop: BotDesktopStatus(supported: false, installed: false),
                realBrowserProfileAvailable: false,
                realBrowserProfileBlocker: "no_profile",
                gatewayRunning: true
            )
        ])
        let localModel = BrowserSettingsModel(transport: localCloud, restartDelays: [.milliseconds(10)])
        await localModel.load()
        #expect(localModel.currentMode == .headless)
        #expect(localModel.isUsingLightpanda)
        #expect(localModel.realProfileBlockerMessage?.contains("create a browser profile") == true)
        // Tapping Fresh Headless while Lightpanda is active must NOT early-return: it resets engine to Chromium and requests restart.
        await localModel.selectMode(.headless)
        #expect(localCloud.profiles["default"]?.config.engine == "auto")
        #expect(localCloud.profiles["default"]?.config.cloudProvider == "local")
        #expect(!localModel.isUsingLightpanda)
        #expect(localModel.needsRestart)
        await localModel.restart()
        #expect(!localModel.needsRestart)

        // Ready terminal sandbox with Lightpanda reports headless (not Bot Browser) until switched back to Chromium.
        let sandboxLP = MockBrowserTransport(profiles: [
            "default": BrowserEnvironment(
                config: BrowserConfig(engine: "lightpanda"),
                desktop: BotDesktopStatus(supported: true, installed: true, placement: "terminal:docker"),
                gatewayRunning: true
            )
        ])
        let sandboxLPModel = BrowserSettingsModel(transport: sandboxLP)
        await sandboxLPModel.load()
        #expect(sandboxLPModel.hostKind == .linuxReady)
        #expect(sandboxLPModel.isTerminalSandbox)
        #expect(sandboxLPModel.currentMode == .headless)
        await sandboxLPModel.selectMode(.botBrowser)
        #expect(sandboxLP.profiles["default"]?.config.engine == "auto")
        #expect(sandboxLPModel.currentMode == .botBrowser)
        #expect(sandboxLPModel.needsRestart)

        // Read-only host quiets recommendation and blocks install.
        let readOnly = MockBrowserTransport(profiles: [
            "default": BrowserEnvironment(
                config: BrowserConfig(),
                desktop: BotDesktopStatus(supported: true, installed: false, installCommand: "sudo apt-get install ..."),
                canWriteConfig: false
            )
        ])
        let roModel = BrowserSettingsModel(transport: readOnly)
        await roModel.load()
        #expect(!roModel.needsRecommendedSetup)
        await roModel.installAndEnableBotBrowser()
        #expect(roModel.problem?.contains("administrator") == true)

        // Remote cloud + live CDP can both be cleared cleanly via switchToManagedBrowser(),
        // writing `cloud_provider: "local"` and requiring a restart so cached cloud providers clear.
        let custom = MockBrowserTransport(profiles: [
            "default": BrowserEnvironment(
                config: BrowserConfig(cdpURL: "wss://user:pass@browser.example:9222?token=secret", cloudProvider: "browserbase"),
                desktop: BotDesktopStatus(supported: false, installed: false),
                liveCDPDisplay: "ws://127.0.0.1:9222",
                gatewayRunning: true
            )
        ])
        let customModel = BrowserSettingsModel(transport: custom, restartDelays: [.milliseconds(10)])
        await customModel.load()
        #expect(customModel.currentMode == .custom)
        #expect(customModel.settingsSummary == "Cloud")
        await customModel.switchToManagedBrowser()
        #expect(customModel.currentMode == .headless)
        #expect(custom.profiles["default"]?.config.cloudProvider == "local")
        #expect(custom.disconnectedCDP)
        #expect(customModel.needsRestart)
        // Changing headed back to its initial false value must NOT drop the backend restart requirement.
        await customModel.selectMode(.dedicated)
        #expect(customModel.needsRestart)
        await customModel.restart()
        #expect(!customModel.needsRestart)

        // Environment-backed BROWSER_CDP_URL stays External after disconnect and explains why.
        let envCDP = MockBrowserTransport(profiles: [
            "default": BrowserEnvironment(
                config: BrowserConfig(),
                desktop: BotDesktopStatus(supported: false, installed: false),
                liveCDPDisplay: "http://127.0.0.1:9222"
            )
        ])
        envCDP.keepLiveCDPOnDisconnect = true
        let envCDPModel = BrowserSettingsModel(transport: envCDP)
        await envCDPModel.load()
        await envCDPModel.switchToManagedBrowser()
        #expect(envCDPModel.currentMode == .custom)
        #expect(envCDPModel.problem?.contains("BROWSER_CDP_URL") == true)

        // Disconnect RPC failure surfaces as an error instead of being silently swallowed.
        envCDP.failDisconnect = true
        await envCDPModel.switchToManagedBrowser()
        #expect(envCDPModel.problem?.contains("Couldn't switch back") == true)
    }

    @Test func overlappingLoadsIgnoreStaleResponse() async throws {
        let slowFirst = MockBrowserTransport(profiles: [
            "default": BrowserEnvironment(
                config: BrowserConfig(userDataDir: "stale-dir"),
                desktop: BotDesktopStatus(supported: false, installed: false)
            )
        ])
        slowFirst.loadDelayOnFirstCall = .milliseconds(120)
        let model = BrowserSettingsModel(transport: slowFirst)
        let firstLoad = Task { await model.load() }
        try await Task.sleep(for: .milliseconds(20))
        slowFirst.profiles["default"] = BrowserEnvironment(
            config: BrowserConfig(userDataDir: "fresh-dir"),
            desktop: BotDesktopStatus(supported: false, installed: false)
        )
        await model.load()
        await firstLoad.value
        #expect(model.environment?.config.userDataDir == "fresh-dir")
    }

    @Test func remembersBrowserDecisionPerInstallIDAndFreshMacDefaultLeavesPersonalChromeAlone() async throws {
        let suiteName = "hermes.browser-decision-test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let nasA = MockBrowserTransport(
            profiles: [
                "default": BrowserEnvironment(
                    config: BrowserConfig(),
                    desktop: BotDesktopStatus(supported: true, installed: true)
                )
            ],
            installID: "install-nas-a"
        )
        let first = BrowserSettingsModel(transport: nasA, decisionDefaults: defaults)
        await first.load()
        #expect(first.shouldPromptOnBrowserUse)
        #expect(first.browserUsePromptMessage.contains("Bot Browser"))

        // Choosing "Keep headless" remembers the decision for install-nas-a across relaunches.
        first.markSetupDecided()
        #expect(!first.shouldPromptOnBrowserUse)
        #expect(!first.needsRecommendedSetup)

        let reopenedSame = BrowserSettingsModel(transport: nasA, decisionDefaults: defaults)
        await reopenedSame.load()
        #expect(reopenedSame.isSetupDecided)
        #expect(!reopenedSame.shouldPromptOnBrowserUse)
        #expect(!reopenedSame.needsRecommendedSetup)

        // A different gateway installID is NOT affected by install-nas-a's dismissal.
        let nasB = MockBrowserTransport(
            profiles: [
                "default": BrowserEnvironment(
                    config: BrowserConfig(),
                    desktop: BotDesktopStatus(supported: true, installed: false, installCommand: "sudo apt-get install ..."),
                    canUpdateHermes: false
                )
            ],
            installID: "install-nas-b"
        )
        let second = BrowserSettingsModel(transport: nasB, decisionDefaults: defaults)
        await second.load()
        #expect(!second.isSetupDecided)
        #expect(second.shouldPromptOnBrowserUse)
        #expect(second.browserUsePromptMessage.contains("desktop container image"))

        // Fresh Mac install default sets isolated `hermie-browser` without touching real Chrome logins,
        // and leaves an already-configured gateway untouched.
        let pretend = try await Pretend(whenBusy: "browser-mac")
        defer { withExtendedLifetime(pretend) {} }
        let roster = RosterModel(gateway: (pretend.address, "demo"))
        await roster.load()
        let client = try #require(roster.webClient)
        let before = try await client.browserEnvironment(profile: nil)
        #expect(before.config.userDataDir.isEmpty)

        await RosterModel.applyFreshMacBrowserDefault(using: client)
        let after = try await client.browserEnvironment(profile: nil)
        #expect(after.config.userDataDir == "hermie-browser")
        #expect(!after.config.useRealProfile)
        #expect(after.config.cloudProvider == "local")

        // Already-configured custom path must NOT be overwritten.
        try await client.saveBrowserConfig(BrowserConfigPatch(userDataDir: "/custom/dir"), profile: nil)
        await RosterModel.applyFreshMacBrowserDefault(using: client)
        let kept = try await client.browserEnvironment(profile: nil)
        #expect(kept.config.userDataDir == "/custom/dir")

        let macModel = BrowserSettingsModel(transport: client, isLocalMac: true, decisionDefaults: defaults)
        await macModel.load()
        #expect(macModel.currentMode == .dedicated)
        #expect(!macModel.shouldPromptOnBrowserUse)
    }

    @Test func cancellingInitialLoadStaysRetryableAndPersistsPendingDecisionWhenInstallIDArrives() async throws {
        let suiteName = "hermes.browser-cancel-test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let mock = MockBrowserTransport(
            profiles: [
                "default": BrowserEnvironment(
                    config: BrowserConfig(),
                    desktop: BotDesktopStatus(supported: true, installed: true)
                )
            ],
            installID: nil
        )
        mock.loadDelayOnFirstCall = .milliseconds(250)

        let model = BrowserSettingsModel(transport: mock, decisionDefaults: defaults)
        let firstTask = Task { await model.load() }
        try await Task.sleep(for: .milliseconds(30))
        firstTask.cancel()
        await firstTask.value

        // Cancellation must leave phase as `.loading` (NOT `.failed`) so subsequent checks can retry.
        #expect(model.phase == .loading)

        await model.load()
        #expect(model.phase == .loaded)
        #expect(model.shouldPromptOnBrowserUse)

        // Decision made before installID was known stays in memory, then persists once installID arrives.
        model.markSetupDecided()
        #expect(!model.shouldPromptOnBrowserUse)
        mock.installID = "install-late-id"
        await model.load()

        let nextLaunch = BrowserSettingsModel(transport: mock, decisionDefaults: defaults)
        await nextLaunch.load()
        #expect(nextLaunch.isSetupDecided)
        #expect(!nextLaunch.shouldPromptOnBrowserUse)
    }

    @Test func resumesEnableAfterMidInstallDisconnectTracksSecondaryRestartAndRecordsExplicitHeadlessChoice() async throws {
        // 1. Mid-install disconnect (`browser-linux-install-drop` pattern): once packages finish
        // installing on the host, the next load/reconnect automatically enables Bot Browser and starts the screen.
        let dropMock = MockBrowserTransport(
            profiles: [
                "default": BrowserEnvironment(
                    config: BrowserConfig(),
                    desktop: BotDesktopStatus(supported: true, installed: false, installCommand: "sudo apt-get install ..."),
                    gatewayRunning: true
                )
            ],
            installID: "install-drop-host"
        )
        dropMock.failInstallWithConnectionLost = true
        let dropModel = BrowserSettingsModel(transport: dropMock)
        await dropModel.load()
        #expect(dropModel.hostKind == .linuxNeedsPackages)

        await dropModel.installAndEnableBotBrowser()
        #expect(dropModel.problem?.contains("Connection interrupted") == true)
        #expect(dropModel.currentMode == .headless)

        // Simulate packages finishing on the server while disconnected, then reconnecting / tapping Check Again.
        dropMock.profiles["default"] = BrowserEnvironment(
            config: BrowserConfig(),
            desktop: BotDesktopStatus(supported: true, installed: true, running: false),
            gatewayRunning: true
        )
        await dropModel.load()
        #expect(dropModel.problem == nil)
        #expect(dropModel.hostKind == .linuxReady)
        #expect(dropModel.currentMode == .botBrowser)
        #expect(dropModel.isDesktopRunning)
        #expect(dropModel.needsRestart)
        #expect(dropModel.isSetupDecided)

        // 2. Secondary profile headed/Lightpanda change triggers needsRestart even when default stays headless.
        let secondaryMock = MockBrowserTransport(profiles: [
            "default": BrowserEnvironment(
                config: BrowserConfig(headed: false),
                desktop: BotDesktopStatus(supported: true, installed: true, running: false),
                gatewayRunning: true,
                profiles: ["default", "trips"]
            ),
            "trips": BrowserEnvironment(
                config: BrowserConfig(headed: true, botDesktopAutoStart: true),
                desktop: BotDesktopStatus(supported: true, installed: true, running: true),
                gatewayRunning: true,
                profiles: ["default", "trips"]
            ),
        ])
        let secondaryModel = BrowserSettingsModel(transport: secondaryMock)
        await secondaryModel.load()
        await secondaryModel.selectMode(.persistentHeadless)
        #expect(secondaryMock.profiles["trips"]?.config.headed == false)
        #expect(secondaryMock.profiles["trips"]?.desktop?.running == false)
        #expect(secondaryModel.needsRestart)

        // 3. Explicitly choosing the already-active Fresh Headless mode in Settings records the decision.
        let suiteName = "hermes.browser-explicit-headless.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let untouched = MockBrowserTransport(
            profiles: [
                "default": BrowserEnvironment(
                    config: BrowserConfig(),
                    desktop: BotDesktopStatus(supported: true, installed: true)
                )
            ],
            installID: "install-explicit-headless"
        )
        let headlessModel = BrowserSettingsModel(transport: untouched, decisionDefaults: defaults)
        await headlessModel.load()
        #expect(headlessModel.currentMode == .headless)
        #expect(headlessModel.needsRecommendedSetup)
        #expect(headlessModel.shouldPromptOnBrowserUse)

        await headlessModel.selectMode(.headless)
        #expect(headlessModel.isSetupDecided)
        #expect(!headlessModel.needsRecommendedSetup)
        #expect(!headlessModel.shouldPromptOnBrowserUse)
        // 4. Partial secondary-profile failure remains retryable even after `load()` clears `problem`.
        let partialMock = MockBrowserTransport(profiles: [
            "default": BrowserEnvironment(
                config: BrowserConfig(),
                desktop: BotDesktopStatus(supported: true, installed: true),
                profiles: ["default", "trips"]
            ),
            "trips": BrowserEnvironment(
                config: BrowserConfig(),
                desktop: BotDesktopStatus(supported: true, installed: true),
                profiles: ["default", "trips"]
            ),
        ])
        partialMock.failSaveProfiles = ["trips"]
        let partialModel = BrowserSettingsModel(transport: partialMock)
        await partialModel.load()
        await partialModel.selectMode(.persistentHeadless)
        #expect(partialModel.problem?.contains("trips") == true)
        #expect(partialMock.profiles["trips"]?.config.userDataDir == "")

        // Reopening Settings calls `load()` which clears `problem`; re-selecting the same mode must still retry `trips`.
        await partialModel.load()
        #expect(partialModel.problem == nil)
        partialMock.failSaveProfiles = []
        await partialModel.selectMode(.persistentHeadless)
        #expect(partialModel.problem == nil)
        #expect(partialMock.profiles["trips"]?.config.userDataDir == "hermie-browser")
    }

    @Test func olderGatewayMarksUnsupportedWithoutError() async throws {
        let pretend = try await Pretend(whenBusy: "browser-old")
        defer { withExtendedLifetime(pretend) {} }

        let client = GatewayClient(endpoint: try #require(GatewayEndpoint(pretend.address)), token: "demo")
        await client.connect()
        defer { Task { await client.disconnect() } }

        let model = BrowserSettingsModel(transport: client)
        await model.load()
        #expect(model.phase == .unsupported)
        #expect(model.settingsSummary == nil)
        #expect(!model.needsRecommendedSetup)
    }
}

private final class MockBrowserTransport: BrowserSettingsTransport, @unchecked Sendable {
    var profiles: [String: BrowserEnvironment]
    var installID: String?
    var disconnectedCDP = false
    var keepLiveCDPOnDisconnect = false
    var failDisconnect = false
    var failInstallWithConnectionLost = false
    var failSaveProfiles: Set<String> = []
    var loadDelayOnFirstCall: Duration?
    private var loadCalls = 0

    init(profiles: [String: BrowserEnvironment], installID: String? = nil) {
        self.profiles = profiles
        self.installID = installID
    }

    func browserEnvironment(profile: String?) async throws -> BrowserEnvironment {
        loadCalls += 1
        let isFirst = loadCalls == 1
        let key = (profile?.isEmpty == false ? profile! : "default")
        guard let snapshot = profiles[key] else { throw GatewayError.unsupported(method: "config.get") }
        if isFirst, let delay = loadDelayOnFirstCall {
            try await Task.sleep(for: delay)
        }
        return snapshot
    }

    func saveBrowserConfig(_ patch: BrowserConfigPatch, profile: String?) async throws {
        let key = (profile?.isEmpty == false ? profile! : "default")
        if failSaveProfiles.contains(key) {
            throw GatewayError.connectionLost("save failed for \(key)")
        }
        guard let env = profiles[key] else { return }
        let old = env.config
        let updated = BrowserConfig(
            headed: patch.headed ?? old.headed,
            useRealProfile: patch.useRealProfile ?? old.useRealProfile,
            userDataDir: patch.userDataDir ?? old.userDataDir,
            engine: patch.engine ?? old.engine,
            cdpURL: patch.cdpURL ?? old.cdpURL,
            cloudProvider: patch.cloudProvider ?? old.cloudProvider,
            botDesktopAutoStart: patch.botDesktopAutoStart ?? old.botDesktopAutoStart,
            botDesktopPlacement: old.botDesktopPlacement
        )
        profiles[key] = BrowserEnvironment(
            config: updated,
            desktop: env.desktop,
            liveCDPDisplay: env.liveCDPDisplay,
            realBrowserProfileAvailable: env.realBrowserProfileAvailable,
            realBrowserProfileBlocker: env.realBrowserProfileBlocker,
            canUpdateHermes: env.canUpdateHermes,
            canWriteConfig: env.canWriteConfig,
            gatewayRunning: env.gatewayRunning,
            profiles: env.profiles,
            parkedProfiles: env.parkedProfiles
        )
    }

    func disconnectBrowserCDP(profile: String?) async throws {
        if failDisconnect {
            throw GatewayError.connectionLost("disconnect failed")
        }
        let key = (profile?.isEmpty == false ? profile! : "default")
        disconnectedCDP = true
        guard let env = profiles[key], !keepLiveCDPOnDisconnect else { return }
        profiles[key] = BrowserEnvironment(
            config: env.config,
            desktop: env.desktop,
            liveCDPDisplay: nil,
            realBrowserProfileAvailable: env.realBrowserProfileAvailable,
            realBrowserProfileBlocker: env.realBrowserProfileBlocker,
            canUpdateHermes: env.canUpdateHermes,
            canWriteConfig: env.canWriteConfig,
            gatewayRunning: env.gatewayRunning,
            profiles: env.profiles,
            parkedProfiles: env.parkedProfiles
        )
    }

    func startBotDesktop(profile: String?) async throws -> BotDesktopStatus {
        let key = (profile?.isEmpty == false ? profile! : "default")
        let old = profiles[key]?.desktop ?? BotDesktopStatus(supported: true, installed: true)
        let started = BotDesktopStatus(
            profile: old.profile, supported: old.supported, installed: old.installed,
            running: true, display: ":20", placement: old.placement
        )
        if let env = profiles[key] {
            profiles[key] = BrowserEnvironment(
                config: env.config, desktop: started, liveCDPDisplay: env.liveCDPDisplay,
                realBrowserProfileAvailable: env.realBrowserProfileAvailable,
                realBrowserProfileBlocker: env.realBrowserProfileBlocker,
                canUpdateHermes: env.canUpdateHermes, canWriteConfig: env.canWriteConfig,
                gatewayRunning: env.gatewayRunning, profiles: env.profiles,
                parkedProfiles: env.parkedProfiles
            )
        }
        return started
    }

    func stopBotDesktop(profile: String?) async throws -> BotDesktopStatus {
        let key = (profile?.isEmpty == false ? profile! : "default")
        let old = profiles[key]?.desktop ?? BotDesktopStatus(supported: true, installed: true)
        let stopped = BotDesktopStatus(
            profile: old.profile, supported: old.supported, installed: old.installed,
            running: false, display: nil, placement: old.placement
        )
        if let env = profiles[key] {
            profiles[key] = BrowserEnvironment(
                config: env.config, desktop: stopped, liveCDPDisplay: env.liveCDPDisplay,
                realBrowserProfileAvailable: env.realBrowserProfileAvailable,
                realBrowserProfileBlocker: env.realBrowserProfileBlocker,
                canUpdateHermes: env.canUpdateHermes, canWriteConfig: env.canWriteConfig,
                gatewayRunning: env.gatewayRunning, profiles: env.profiles,
                parkedProfiles: env.parkedProfiles
            )
        }
        return stopped
    }

    func installBotDesktop(
        profile: String?,
        timeout: Duration,
        askSudoPassword: @escaping @Sendable () async -> String?,
        onLog: @escaping @Sendable (String) -> Void
    ) async throws -> BotDesktopInstallResult {
        if failInstallWithConnectionLost {
            throw GatewayError.connectionLost("Connection closed during browser screen install.")
        }
        return BotDesktopInstallResult(exitCode: 0, status: profiles["default"]?.desktop)
    }

    func gatewayInstallID() async -> String? { installID }
    func gatewayIsRunning() async -> Bool? { profiles["default"]?.gatewayRunning }
    func restartGateway() async throws {}
    func gatewayRestart() async throws -> GatewayClient.Restart { .done }
}
