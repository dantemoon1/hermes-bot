import Foundation
import HermesKit
import Observation

/// Transport boundary for `BrowserSettingsModel`, backed by `GatewayClient` in production
/// and mockable in unit tests.
public protocol BrowserSettingsTransport: Sendable {
    func browserEnvironment(profile: String?) async throws -> BrowserEnvironment
    func saveBrowserConfig(_ patch: BrowserConfigPatch, profile: String?) async throws
    func disconnectBrowserCDP(profile: String?) async throws
    func startBotDesktop(profile: String?) async throws -> BotDesktopStatus
    func stopBotDesktop(profile: String?) async throws -> BotDesktopStatus
    func installBotDesktop(
        profile: String?,
        timeout: Duration,
        askSudoPassword: @escaping @Sendable () async -> String?,
        onLog: @escaping @Sendable (String) -> Void
    ) async throws -> BotDesktopInstallResult
    func gatewayInstallID() async -> String?
    func gatewayIsRunning() async -> Bool?
    func restartGateway() async throws
    func gatewayRestart() async throws -> GatewayClient.Restart
    func setMacBrowserEnabled(_ enabled: Bool) async throws -> MacBrowserRoutingStatus
    func fetchMacBrowserStatus() async throws -> MacBrowserRoutingStatus?
}

public extension BrowserSettingsTransport {
    func setMacBrowserEnabled(_ enabled: Bool) async throws -> MacBrowserRoutingStatus {
        throw GatewayError.unsupported(method: "plugin.hermie-device.mac_browser")
    }
    func fetchMacBrowserStatus() async throws -> MacBrowserRoutingStatus? {
        nil
    }
}

extension GatewayClient: BrowserSettingsTransport {}

/// Settings → Browser: detects how Hermes hosts its browser (Mac/desktop, Linux with Bot Screen,
/// bare-metal Linux, Docker container, or terminal sandbox) and offers the recommended one-tap setup.
@MainActor @Observable
public final class BrowserSettingsModel {
    public enum Phase: Equatable {
        case loading
        case loaded
        case unsupported
        case failed(String)
    }

    public enum HostKind: Equatable, Sendable {
        /// macOS, Windows, or an older gateway without Linux Bot Screen support.
        case macOrDesktop
        /// Linux gateway with Bot Screen (`Xvnc` + Xfce) installed and ready.
        case linuxReady
        /// Linux container/managed host missing Bot Screen packages without `sudo` (needs `-desktop` image).
        case linuxContainerNeedsImage
        /// Bare-metal Linux host missing Bot Screen packages where `display.install` can run.
        case linuxNeedsPackages
        /// Linux host without `sudo` or without a supported package manager (needs manual/root setup).
        case linuxNeedsRootCommand
        /// Linux gateway whose screen lives inside a separate terminal sandbox missing the desktop image.
        case linuxTerminalSandbox
    }

    public enum Mode: String, Equatable, Sendable, Identifiable {
        /// Desktop real Chrome/Brave/Edge profile snapshot (`browser.use_real_profile: true`).
        case realProfile
        /// Persistent browser profile dedicated to bots (`browser.user_data_dir: "hermie-browser"`).
        case dedicated
        /// Linux headed Chromium inside Bot Screen with persistent profile (`headed: true`, `auto_start: true`).
        case botBrowser
        /// Linux persistent headless profile (`headed: false`, `user_data_dir: "hermie-browser"`).
        case persistentHeadless
        /// Stock Hermes default: headless throwaway profile wiped each turn.
        case headless
        /// External CDP browser or configured remote cloud browser provider.
        case custom

        public var id: String { rawValue }
    }

    public nonisolated static let desktopDockerImage = "nousresearch/hermes-agent:latest-desktop"
    public nonisolated static let sandboxDesktopDockerImage = "nousresearch/hermes-sandbox:desktop"
    /// Directory name under `HERMES_HOME` for Hermie's dedicated persistent profile.
    /// Deliberately distinct from Hermes's reserved `browser-profile` (which Hermes deletes when
    /// `use_real_profile` is off) and `browser-profiles`.
    public nonisolated static let defaultPersistentProfileDir = "hermie-browser"

    public private(set) var phase: Phase = .loading
    public private(set) var environment: BrowserEnvironment?
    /// The specific mode currently being saved, so only that row shows a spinner.
    public private(set) var savingMode: Mode?
    public private(set) var isRefreshing = false
    public private(set) var isTogglingScreen = false
    public private(set) var isInstalling = false
    public private(set) var isRestarting = false
    public private(set) var isSavingMacRouting = false
    /// Set when `browser.headed` differs from the value cached by the running gateway process.
    public private(set) var needsRestart = false
    public private(set) var installLogLines: [String] = []
    public private(set) var problem: String?
    /// Set when `display.install` returned `NO_SUDO` (`-2`), switching the UI immediately to Docker/root guidance.
    public private(set) var detectedNoSudo = false
    /// True while Hermes is waiting on the host's `sudo` password for `display.install`.
    public private(set) var isAskingSudoPassword = false
    /// Defaults to false (fail-safe) until the Browser page appears on screen.
    public private(set) var isViewVisible = false
    /// Stable gateway installation identifier used to scope browser setup decisions across URL/network switches.
    public private(set) var gatewayInstallID: String?
    /// True once the user explicitly chose a browser mode or dismissed the first-use prompt for this gateway.
    public private(set) var isSetupDecided = false

    public let isLocalMac: Bool

    private static let decidedInstallIDsKey = "hermes.browserSetupDecidedInstallIDs"

    private var initialHeadedByProfile: [String: Bool] = [:]
    private var currentHeadedByProfile: [String: Bool] = [:]
    /// Tracks cached upstream backend changes (`cloud_provider`, `engine`) independently of `headed`.
    private var backendChangedSinceRestart = false
    /// Preserves the user's "Install & Enable" intent across a mid-install disconnect/timeout so recovery finishes enabling once packages are installed (never re-running `display.install`).
    private var pendingEnableAfterInstall = false
    private var isFinishingPendingEnable = false
    /// Remembers a mode whose save partially failed on secondary profiles so reopening Settings still lets re-tapping retry them.
    private var failedSecondaryMode: Mode?
    private var loadGeneration = 0
    private var macRoutingMutationGeneration = 0
    private var pendingMacBrowserRouting: Bool?
    private var pendingSudoID: UUID?
    private var sudoContinuation: CheckedContinuation<String?, Never>?
    private let transportProvider: @MainActor () -> (any BrowserSettingsTransport)?
    private let isCurrent: @MainActor () -> Bool
    private let targetProfiles: @MainActor () -> [String]
    private let restartDelays: [Duration]
    private let installTimeout: Duration
    private let decisionDefaults: UserDefaults?

    public init(
        transport: (any BrowserSettingsTransport)?,
        isLocalMac: Bool = false,
        targetProfiles: @escaping @MainActor () -> [String] = { ["default"] },
        restartDelays: [Duration] = Array(repeating: .seconds(2), count: 45),
        installTimeout: Duration = .seconds(900),
        decisionDefaults: UserDefaults? = nil,
        isCurrent: @escaping @MainActor () -> Bool = { true }
    ) {
        self.transportProvider = { transport }
        self.isLocalMac = isLocalMac
        self.targetProfiles = targetProfiles
        self.restartDelays = restartDelays
        self.installTimeout = installTimeout
        self.decisionDefaults = decisionDefaults
        self.isCurrent = isCurrent
    }

    public init(
        transportProvider: @escaping @MainActor () -> (any BrowserSettingsTransport)?,
        isLocalMac: Bool = false,
        targetProfiles: @escaping @MainActor () -> [String] = { ["default"] },
        restartDelays: [Duration] = Array(repeating: .seconds(2), count: 45),
        installTimeout: Duration = .seconds(900),
        decisionDefaults: UserDefaults? = .standard,
        isCurrent: @escaping @MainActor () -> Bool = { true }
    ) {
        self.transportProvider = transportProvider
        self.isLocalMac = isLocalMac
        self.targetProfiles = targetProfiles
        self.restartDelays = restartDelays
        self.installTimeout = installTimeout
        self.decisionDefaults = decisionDefaults
        self.isCurrent = isCurrent
    }

    private var currentTransport: (any BrowserSettingsTransport)? {
        guard isCurrent() else { return nil }
        return transportProvider()
    }

    public var isCurrentConnection: Bool { isCurrent() && transportProvider() != nil }

    public var isSaving: Bool { savingMode != nil }
    public var isBusy: Bool { isSaving || isTogglingScreen || isInstalling || isRestarting || isSavingMacRouting }

    /// True on remote gateways whose `hermie-device` plugin exposes paired-Mac browser routing.
    public var supportsMacBrowserRouting: Bool {
        !isLocalMac && environment?.macBrowser != nil
    }

    public var macBrowserStatus: MacBrowserRoutingStatus? {
        environment?.macBrowser
    }

    public var macBrowserRoutingEnabled: Bool {
        pendingMacBrowserRouting ?? (environment?.macBrowser?.enabled == true)
    }

    /// Concise status description for the Paired Mac section in Settings → Browser.
    public var macBrowserSubtitle: String {
        let fallbackName: String = switch currentMode {
        case .botBrowser: "Bot Browser"
        case .persistentHeadless: "Persistent Headless"
        case .dedicated: "Dedicated Bot Browser"
        case .realProfile: isLocalMac ? "Mac Browser" : "Computer Browser"
        case .headless: "Fresh Headless"
        case .custom: "external browser"
        }
        guard let status = environment?.macBrowser else {
            return "Browse from your Mac when it’s awake. Uses \(fallbackName) otherwise."
        }
        if status.enabled {
            if status.active, let macName = status.activeMac {
                let profileNote = status.activeMode == "real_profile" ? "browser snapshot" : "isolated browser"
                let verb = status.activeRunning ? "Active on" : "Ready on"
                return "\(verb) \(macName) (\(profileNote)). Uses \(fallbackName) when asleep or locked."
            }
            if !status.lastError.isEmpty {
                return "\(status.lastError) Using \(fallbackName)."
            }
            return "No paired Mac available right now — using \(fallbackName)."
        }
        if let firstMac = status.macs.first(where: \.available) {
            return "\(firstMac.name) is ready. Browse from your Mac when it’s awake, or use \(fallbackName) otherwise."
        }
        return "Browse from your Mac when it’s awake. Uses \(fallbackName) otherwise."
    }

    /// Host-appropriate title for the real-profile browser option.
    public var realBrowserTitle: String {
        isLocalMac ? "Use Mac Browser" : "Use Computer Browser"
    }

    /// True when the gateway routes its browser inside a separate terminal sandbox.
    public var isTerminalSandbox: Bool {
        environment?.desktop?.isInTerminalSandbox == true
    }

    /// True when `browser.engine` is explicitly configured to Lightpanda rather than Chromium.
    public var isUsingLightpanda: Bool {
        environment?.config.usesLightpanda == true
    }

    public var hostKind: HostKind {
        guard let environment else { return .macOrDesktop }
        guard let desktop = environment.desktop, desktop.supported else {
            return .macOrDesktop
        }
        // Check terminal sandbox BEFORE `installed`: upstream sets `installed: true` for sandboxes
        // even when `missing` or `blocker` says the sandbox lacks the desktop stack.
        if desktop.isInTerminalSandbox {
            if !desktop.installed || !desktop.missing.isEmpty || desktop.blocker != nil {
                return .linuxTerminalSandbox
            }
            return .linuxReady
        }
        if desktop.installed {
            return .linuxReady
        }
        if detectedNoSudo {
            return environment.canUpdateHermes ? .linuxNeedsRootCommand : .linuxContainerNeedsImage
        }
        let needsSudo = desktop.installCommand?.hasPrefix("sudo ") == true
        if !environment.canUpdateHermes && (desktop.installCommand == nil || needsSudo) {
            return .linuxContainerNeedsImage
        }
        if desktop.installCommand == nil {
            return .linuxNeedsRootCommand
        }
        return .linuxNeedsPackages
    }

    public var currentMode: Mode {
        guard let environment else { return .headless }
        let config = environment.config
        if environment.effectiveCDPDisplay != nil || config.hasRemoteCloudProvider {
            return .custom
        }
        switch hostKind {
        case .macOrDesktop:
            if config.useRealProfile { return .realProfile }
            if !config.usesLightpanda && !config.userDataDir.isEmpty { return .dedicated }
            return .headless
        case .linuxReady:
            if config.usesLightpanda { return .headless }
            if isTerminalSandbox { return .botBrowser }
            if config.useRealProfile { return .realProfile }
            if config.headed { return .botBrowser }
            if !config.userDataDir.isEmpty { return .persistentHeadless }
            return .headless
        case .linuxContainerNeedsImage, .linuxNeedsPackages, .linuxNeedsRootCommand, .linuxTerminalSandbox:
            if config.useRealProfile { return .realProfile }
            if !config.usesLightpanda && !config.userDataDir.isEmpty { return .persistentHeadless }
            return .headless
        }
    }

    public var recommendedMode: Mode {
        switch hostKind {
        case .macOrDesktop:
            return environment?.realBrowserProfileAvailable == true ? .realProfile : .dedicated
        case .linuxReady, .linuxContainerNeedsImage, .linuxNeedsPackages, .linuxNeedsRootCommand, .linuxTerminalSandbox:
            return .botBrowser
        }
    }

    /// True when the gateway can be configured, is still on stock throwaway headless defaults,
    /// and the user has not yet explicitly chosen a browser mode or dismissed setup for this gateway.
    public var needsRecommendedSetup: Bool {
        guard phase == .loaded, !isSetupDecided, let environment, environment.canWriteConfig else { return false }
        if currentMode == .custom { return false }
        switch hostKind {
        case .macOrDesktop:
            return currentMode == .headless
        case .linuxReady:
            return currentMode != .botBrowser && currentMode != .realProfile
        case .linuxTerminalSandbox:
            return true
        case .linuxContainerNeedsImage, .linuxNeedsPackages, .linuxNeedsRootCommand:
            // If the user deliberately chose Persistent Headless meanwhile, quiet the badge while still offering the upgrade inside the page.
            return currentMode == .headless
        }
    }

    /// True when a first-browser-use inline prompt should offer one-tap browser setup in chat.
    public var shouldPromptOnBrowserUse: Bool {
        needsRecommendedSetup
    }

    /// Concise copy for the quiet first-browser-use inline card in chat.
    public var browserUsePromptMessage: String {
        switch hostKind {
        case .macOrDesktop:
            return "Hermes is using a throwaway browser. Switch to a persistent browser so fewer sites block your bots."
        case .linuxContainerNeedsImage, .linuxTerminalSandbox:
            return "Hermes is using a throwaway browser. Switch to the desktop container image so fewer sites block your bots."
        case .linuxReady where currentMode == .persistentHeadless:
            return "Enable Bot Browser so you can watch and take control in chat and fewer sites block your bots."
        case .linuxReady, .linuxNeedsPackages, .linuxNeedsRootCommand:
            return "Hermes is using a throwaway browser. Enable Bot Browser so logins persist and fewer sites block your bots."
        }
    }

    /// Records that the user made an explicit browser decision (or chose to keep headless) for this
    /// gateway `installID`, quieting both the first-browser-use prompt and the Settings badge.
    public func markSetupDecided() {
        isSetupDecided = true
        guard let id = gatewayInstallID, !id.isEmpty, let decisionDefaults else { return }
        var stored = Set(decisionDefaults.stringArray(forKey: Self.decidedInstallIDsKey) ?? [])
        stored.insert(id)
        decisionDefaults.set(Array(stored).sorted(), forKey: Self.decidedInstallIDsKey)
    }

    /// Compact summary shown on the Settings list row.
    public var settingsSummary: String? {
        guard phase == .loaded else { return nil }
        if currentMode == .custom {
            return environment?.config.hasRemoteCloudProvider == true ? "Cloud" : "External"
        }
        if supportsMacBrowserRouting && macBrowserStatus?.active == true {
            return "Paired Mac"
        }
        if needsRecommendedSetup { return "Set up" }
        switch currentMode {
        case .realProfile: return isLocalMac ? "Mac browser" : "Computer browser"
        case .botBrowser: return "Bot browser"
        case .dedicated: return "Dedicated"
        case .persistentHeadless: return "Persistent"
        case .headless: return "Headless"
        case .custom: return "External"
        }
    }

    public var isDesktopRunning: Bool {
        environment?.desktop?.running == true
    }

    public var desktopBlocker: String? {
        environment?.desktop?.blocker
    }

    public var installCommand: String? {
        environment?.desktop?.installCommand
    }

    /// Root-ready command stripped of leading `sudo ` for hosts that have no `sudo`.
    public var rootInstallCommand: String? {
        guard let command = installCommand else { return nil }
        return command.hasPrefix("sudo ") ? String(command.dropFirst("sudo ".count)) : command
    }

    /// Human-readable explanation when real-profile browsing is unavailable on a desktop host.
    public var realProfileBlockerMessage: String? {
        guard let environment, !environment.realBrowserProfileAvailable else { return nil }
        switch environment.realBrowserProfileBlocker {
        case "no_default_browser":
            return "Set Chrome, Brave, or Edge as your default browser to use its logins."
        case "no_profile":
            return "Open Chrome, Brave, or Edge once to create a browser profile."
        case let other? where !other.isEmpty:
            return other
        default:
            return "No compatible Chrome, Brave, or Edge profile was found on this host."
        }
    }

    public var canWriteConfig: Bool {
        environment?.canWriteConfig ?? true
    }

    public var latestInstallLine: String? {
        installLogLines.last
    }

    /// True when the stopped screen will actually auto-start on the next browser call.
    public var willScreenAutoStart: Bool {
        isTerminalSandbox || environment?.config.botDesktopAutoStart == true
    }

    /// Updates whether the Browser settings view is currently visible. Leaving while an install
    /// is running cancels any pending sudo prompt so Hermes doesn't stall waiting for 5 minutes.
    public func setViewVisible(_ visible: Bool) {
        isViewVisible = visible
        if !visible {
            cancelPendingSudo()
        }
    }

    public func load(clearProblem: Bool = true) async {
        guard let transport = currentTransport else {
            phase = .failed("Not connected.")
            return
        }
        loadGeneration += 1
        let myGeneration = loadGeneration
        let myMacMutation = macRoutingMutationGeneration
        if environment == nil { phase = .loading } else { isRefreshing = true }
        if clearProblem { problem = nil }
        defer {
            if loadGeneration == myGeneration { isRefreshing = false }
        }
        do {
            async let envTask = transport.browserEnvironment(profile: nil)
            async let installIDTask = transport.gatewayInstallID()
            let loaded = try await envTask
            let resolvedInstallID = await installIDTask
            guard isCurrent(), loadGeneration == myGeneration else { return }
            if initialHeadedByProfile["default"] == nil {
                initialHeadedByProfile["default"] = loaded.config.headed
            }
            currentHeadedByProfile["default"] = loaded.config.headed
            if let resolvedInstallID, !resolvedInstallID.isEmpty {
                gatewayInstallID = resolvedInstallID
                if let decisionDefaults {
                    var stored = Set(decisionDefaults.stringArray(forKey: Self.decidedInstallIDsKey) ?? [])
                    if isSetupDecided {
                        if stored.insert(resolvedInstallID).inserted {
                            decisionDefaults.set(Array(stored).sorted(), forKey: Self.decidedInstallIDsKey)
                        }
                    } else if stored.contains(resolvedInstallID) {
                        isSetupDecided = true
                    }
                }
            }
            // Never overwrite a newer `setMacBrowserRouting` write with an older in-flight refresh,
            // and clear stale Mac status if the plugin was removed/downgraded (`GatewayError.unsupported`).
            var effectiveMacBrowser = loaded.macBrowser
            if effectiveMacBrowser == nil, macRoutingMutationGeneration == myMacMutation, let priorMac = environment?.macBrowser {
                do {
                    effectiveMacBrowser = try await transport.fetchMacBrowserStatus()
                } catch GatewayError.unsupported {
                    effectiveMacBrowser = nil
                } catch {
                    effectiveMacBrowser = priorMac
                }
            }
            guard isCurrent(), loadGeneration == myGeneration else { return }
            // Re-check mutation generation at publication in case a toggle completed during any await above.
            if macRoutingMutationGeneration != myMacMutation {
                effectiveMacBrowser = environment?.macBrowser
            }
            if effectiveMacBrowser != loaded.macBrowser {
                environment = BrowserEnvironment(
                    config: loaded.config,
                    desktop: loaded.desktop,
                    liveCDPDisplay: loaded.liveCDPDisplay,
                    realBrowserProfileAvailable: loaded.realBrowserProfileAvailable,
                    realBrowserProfileBlocker: loaded.realBrowserProfileBlocker,
                    canUpdateHermes: loaded.canUpdateHermes,
                    canWriteConfig: loaded.canWriteConfig,
                    gatewayRunning: loaded.gatewayRunning,
                    profiles: loaded.profiles,
                    parkedProfiles: loaded.parkedProfiles,
                    macBrowser: effectiveMacBrowser
                )
            } else {
                environment = loaded
            }
            if loaded.desktop?.installed == true {
                detectedNoSudo = false
            }
            phase = .loaded
            if pendingEnableAfterInstall, !isFinishingPendingEnable, loaded.desktop?.installed == true {
                pendingEnableAfterInstall = false
                if loaded.canWriteConfig, currentMode != .custom,
                   currentMode != .botBrowser || loaded.desktop?.running != true {
                    isFinishingPendingEnable = true
                    savingMode = .botBrowser
                    defer {
                        isFinishingPendingEnable = false
                        savingMode = nil
                    }
                    await finishEnablingBotBrowser(priorConfig: loaded.config, transport: transport)
                }
            }
        } catch is CancellationError {
            // Leave `phase` untouched (.loading if not yet loaded) so a cancelled view task never poisons retries.
            return
        } catch GatewayError.unsupported {
            guard isCurrent(), loadGeneration == myGeneration else { return }
            phase = .unsupported
        } catch {
            guard isCurrent(), loadGeneration == myGeneration else { return }
            if environment == nil {
                phase = .failed(GatewayProblem.text(for: error))
            } else if clearProblem {
                problem = GatewayProblem.text(for: error)
            }
        }
    }

    /// Switches the gateway's browser mode across active bot profiles, building each profile's
    /// patch from its own existing config so bots never overwrite or share each other's directories.
    public func selectMode(_ mode: Mode) async {
        guard let transport = currentTransport, !isBusy else { return }
        guard mode != .custom else { return }
        guard canWriteConfig else {
            problem = "Browser settings are managed by this server's administrator."
            return
        }
        pendingEnableAfterInstall = false
        let priorConfig = environment?.config
        // Allow re-tapping the active mode if there was a partial failure (`problem != nil`),
        // if Lightpanda is currently active (tapping switches engine back to Chromium), or
        // if Bot Browser still needs auto-start/screen activation; otherwise record the explicit choice and no-op.
        if mode == currentMode, problem == nil, failedSecondaryMode != mode, priorConfig?.usesLightpanda != true {
            let needsBotBrowserFinish = mode == .botBrowser && (priorConfig?.botDesktopAutoStart != true || !isDesktopRunning)
            if !needsBotBrowserFinish {
                markSetupDecided()
                return
            }
        }

        savingMode = mode
        problem = nil
        defer { savingMode = nil }

        let primaryPatch = patchForMode(mode, existing: priorConfig)
        let shouldStopScreens = (mode == .headless || mode == .persistentHeadless || mode == .realProfile)

        var saveProblem: String?
        do {
            let outcome = try await saveAcrossProfiles(
                mode: mode,
                primaryPatch: primaryPatch,
                stopScreens: shouldStopScreens,
                transport: transport
            )
            if !outcome.failed.isEmpty {
                failedSecondaryMode = mode
                saveProblem = "Saved for the main bot, but couldn't update: \(outcome.failed.joined(separator: ", "))."
            } else {
                failedSecondaryMode = nil
            }
            markSetupDecided()

            if let newHeaded = primaryPatch.headed {
                if initialHeadedByProfile["default"] == nil {
                    initialHeadedByProfile["default"] = priorConfig?.headed ?? false
                }
                currentHeadedByProfile["default"] = newHeaded
            }
            await updateRestartNeed(
                backendChanged: priorConfig?.usesLightpanda == true || outcome.secondaryClearedBackend,
                transport: transport
            )

            if mode == .botBrowser, environment?.desktop?.installed == true, !isDesktopRunning {
                do {
                    _ = try await transport.startBotDesktop(profile: nil)
                } catch {
                    saveProblem = saveProblem ?? "Mode saved, but the browser screen couldn't start: \(GatewayProblem.text(for: error))"
                }
            } else if shouldStopScreens, isDesktopRunning {
                do {
                    _ = try await transport.stopBotDesktop(profile: nil)
                } catch {
                    saveProblem = saveProblem ?? "Mode saved, but the running browser screen couldn't stop: \(GatewayProblem.text(for: error))"
                }
            }

            await load(clearProblem: false)
            problem = saveProblem
        } catch {
            problem = "Couldn't save browser settings. \(GatewayProblem.text(for: error))"
        }
    }

    /// Clears external CDP / remote cloud browser overrides on the main profile so the gateway
    /// returns to a managed browser mode.
    public func switchToManagedBrowser() async {
        guard let transport = currentTransport, !isBusy else { return }
        guard canWriteConfig else {
            problem = "Browser settings are managed by this server's administrator."
            return
        }
        savingMode = .custom
        problem = nil
        defer { savingMode = nil }
        var savedCloudReset = false
        do {
            let hadConfigCDP = environment?.config.cdpURL.isEmpty == false
            let hadRemoteCloud = environment?.config.hasRemoteCloudProvider == true
            let hadLiveCDP = environment?.liveCDPDisplay != nil
            var patch = BrowserConfigPatch()
            if hadConfigCDP { patch.cdpURL = "" }
            if hadRemoteCloud { patch.cloudProvider = "local" }
            if patch != BrowserConfigPatch() {
                try await transport.saveBrowserConfig(patch, profile: nil)
                savedCloudReset = hadRemoteCloud
            }
            if hadLiveCDP {
                try await transport.disconnectBrowserCDP(profile: nil)
            }
            if savedCloudReset {
                await updateRestartNeed(backendChanged: true, transport: transport)
            }
            await load(clearProblem: false)
            if currentMode == .custom, environment?.liveCDPDisplay != nil {
                problem = "An external browser is still set by the host environment (BROWSER_CDP_URL). Remove it on the host to use a managed browser."
            }
        } catch {
            if savedCloudReset {
                await updateRestartNeed(backendChanged: true, transport: transport)
                await load(clearProblem: false)
            }
            problem = "Couldn't switch back to the managed browser. \(GatewayProblem.text(for: error))"
        }
    }

    /// Starts or stops the Linux Bot Screen directly.
    public func toggleDesktopRunning() async {
        guard let transport = currentTransport, !isBusy, let desktop = environment?.desktop, desktop.installed else { return }
        if !desktop.running, let blocker = desktop.blocker {
            problem = blocker
            return
        }
        isTogglingScreen = true
        problem = nil
        defer { isTogglingScreen = false }
        do {
            if desktop.running {
                _ = try await transport.stopBotDesktop(profile: nil)
            } else {
                _ = try await transport.startBotDesktop(profile: nil)
            }
            await load()
        } catch {
            problem = "Couldn't \(desktop.running ? "stop" : "start") the browser screen. \(GatewayProblem.text(for: error))"
        }
    }

    /// Enables or disables paired-Mac browser routing on the gateway (takes effect immediately, no restart).
    public func setMacBrowserRouting(_ enabled: Bool) async {
        guard let transport = currentTransport, !isBusy, supportsMacBrowserRouting else { return }
        guard enabled != macBrowserRoutingEnabled else { return }
        macRoutingMutationGeneration += 1
        pendingMacBrowserRouting = enabled
        isSavingMacRouting = true
        problem = nil
        defer {
            pendingMacBrowserRouting = nil
            isSavingMacRouting = false
        }
        do {
            let updated = try await transport.setMacBrowserEnabled(enabled)
            guard isCurrent() else { return }
            if let current = environment {
                environment = BrowserEnvironment(
                    config: current.config,
                    desktop: current.desktop,
                    liveCDPDisplay: current.liveCDPDisplay,
                    realBrowserProfileAvailable: current.realBrowserProfileAvailable,
                    realBrowserProfileBlocker: current.realBrowserProfileBlocker,
                    canUpdateHermes: current.canUpdateHermes,
                    canWriteConfig: current.canWriteConfig,
                    gatewayRunning: current.gatewayRunning,
                    profiles: current.profiles,
                    parkedProfiles: current.parkedProfiles,
                    macBrowser: updated
                )
            }
            if enabled {
                markSetupDecided()
            }
        } catch {
            problem = "Couldn't update paired Mac browser routing. \(GatewayProblem.text(for: error))"
        }
    }

    /// Installs Bot Screen packages on bare-metal Linux, then enables headed Bot Browser once
    /// installation succeeds (never mutating config speculatively before sudo/apt finishes).
    public func installAndEnableBotBrowser() async {
        guard let transport = currentTransport, !isBusy else { return }
        guard canWriteConfig else {
            problem = "Browser settings are managed by this server's administrator."
            return
        }
        isInstalling = true
        installLogLines = []
        problem = nil
        defer {
            cancelPendingSudo()
            isInstalling = false
        }

        let priorConfig = environment?.config
        do {
            let result = try await transport.installBotDesktop(
                profile: nil,
                timeout: installTimeout,
                askSudoPassword: { [weak self] in
                    await self?.requestSudoPassword()
                },
                onLog: { [weak self] line in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.installLogLines.append(line)
                        if self.installLogLines.count > 40 {
                            self.installLogLines.removeFirst(self.installLogLines.count - 40)
                        }
                    }
                }
            )
            guard isCurrent() else { return }

            if result.needsRootOrContainerImage {
                pendingEnableAfterInstall = false
                detectedNoSudo = true
                await load(clearProblem: true)
                return
            }
            if result.wasCancelled {
                pendingEnableAfterInstall = false
                await load(clearProblem: false)
                problem = "Installation cancelled."
                return
            }
            guard result.succeeded else {
                pendingEnableAfterInstall = false
                await load(clearProblem: false)
                problem = result.lastLogLine ?? "Browser screen installation failed."
                return
            }

            pendingEnableAfterInstall = false
            let activeTransport = currentTransport ?? transport
            await finishEnablingBotBrowser(priorConfig: priorConfig, transport: activeTransport)
        } catch let GatewayError.rejected(code, message)
            where code == 5300 && message.localizedCaseInsensitiveContains("already running") {
            guard isCurrent() else { return }
            pendingEnableAfterInstall = true
            await load(clearProblem: false)
            if pendingEnableAfterInstall {
                problem = "Browser screen installation is already running on the server. Tap Check Again in a moment."
            }
        } catch GatewayError.connectionLost, GatewayError.timedOut {
            guard isCurrent() else { return }
            pendingEnableAfterInstall = true
            await load(clearProblem: false)
            if pendingEnableAfterInstall {
                problem = "Connection interrupted during installation. Bot Browser will finish enabling once the server reconnects and packages finish installing."
            }
        } catch {
            guard isCurrent() else { return }
            pendingEnableAfterInstall = false
            await load(clearProblem: false)
            problem = "Couldn't install browser screen packages. \(GatewayProblem.text(for: error))"
        }
    }

    private func finishEnablingBotBrowser(
        priorConfig: BrowserConfig?,
        transport: any BrowserSettingsTransport
    ) async {
        var postInstallNote: String?
        let primaryPatch = patchForMode(.botBrowser, existing: priorConfig)
        do {
            let outcome = try await saveAcrossProfiles(
                mode: .botBrowser,
                primaryPatch: primaryPatch,
                stopScreens: false,
                transport: transport
            )
            if !outcome.failed.isEmpty {
                failedSecondaryMode = .botBrowser
                postInstallNote = "Installed, but couldn't update settings for: \(outcome.failed.joined(separator: ", "))."
            } else {
                failedSecondaryMode = nil
            }
            markSetupDecided()
            if initialHeadedByProfile["default"] == nil {
                initialHeadedByProfile["default"] = priorConfig?.headed ?? false
            }
            currentHeadedByProfile["default"] = true
            await updateRestartNeed(
                backendChanged: priorConfig?.usesLightpanda == true || outcome.secondaryClearedBackend,
                transport: transport
            )
        } catch {
            postInstallNote = "Packages installed, but couldn't save browser settings. \(GatewayProblem.text(for: error))"
        }
        do {
            _ = try await transport.startBotDesktop(profile: nil)
        } catch {
            postInstallNote = postInstallNote ?? "Installed, but couldn't start the browser screen: \(GatewayProblem.text(for: error))"
        }
        await load(clearProblem: false)
        problem = postInstallNote
    }

    /// Restarts Hermes so cached `browser.headed` changes take effect on running sessions.
    public func restart() async {
        guard let transport = currentTransport, !isBusy else { return }
        isRestarting = true
        problem = nil
        defer { isRestarting = false }
        do {
            try await transport.restartGateway()
            var isDone = false
            for delay in restartDelays where !isDone {
                try await Task.sleep(for: delay)
                // Always poll through the latest transport so a socket recovery mid-restart still succeeds.
                guard let pollTransport = currentTransport ?? Optional(transport),
                      let state = try? await pollTransport.gatewayRestart() else { continue }
                if state == .failed { throw GatewayError.unexpectedReply(method: "gateway.restart") }
                isDone = state == .done
            }
            guard isDone else {
                problem = "Hermes hasn't finished restarting. Try again in a moment."
                return
            }
            needsRestart = false
            initialHeadedByProfile.removeAll()
            currentHeadedByProfile.removeAll()
            backendChangedSinceRestart = false
            await load()
        } catch {
            problem = "Hermes didn't restart. \(GatewayProblem.text(for: error))"
        }
    }

    public func submitSudoPassword(_ password: String) {
        let continuation = sudoContinuation
        pendingSudoID = nil
        sudoContinuation = nil
        isAskingSudoPassword = false
        continuation?.resume(returning: password.isEmpty ? nil : password)
    }

    public func cancelPendingSudo(id: UUID? = nil) {
        if let id, pendingSudoID != id { return }
        let continuation = sudoContinuation
        pendingSudoID = nil
        sudoContinuation = nil
        isAskingSudoPassword = false
        continuation?.resume(returning: nil)
    }

    private func requestSudoPassword() async -> String? {
        guard isViewVisible else { return nil }
        cancelPendingSudo()
        let promptID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard isViewVisible else {
                    continuation.resume(returning: nil)
                    return
                }
                pendingSudoID = promptID
                sudoContinuation = continuation
                isAskingSudoPassword = true
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPendingSudo(id: promptID)
            }
        }
    }

    private func updateRestartNeed(
        backendChanged: Bool = false,
        transport: any BrowserSettingsTransport
    ) async {
        if backendChanged {
            backendChangedSinceRestart = true
        }
        let headedDiffers = initialHeadedByProfile.contains { slug, baseline in
            (currentHeadedByProfile[slug] ?? baseline) != baseline
        }
        if !headedDiffers && !backendChangedSinceRestart {
            needsRestart = false
            return
        }
        if environment?.gatewayRunning == true {
            needsRestart = true
            return
        }
        if await transport.gatewayIsRunning() == true {
            needsRestart = true
        }
    }

    private func patchForMode(_ mode: Mode, existing: BrowserConfig?) -> BrowserConfigPatch {
        let resetLightpanda: String? = existing?.usesLightpanda == true ? "auto" : nil
        // Pin `cloud_provider: "local"` so host env credentials (Browser Use / Browserbase)
        // never override an explicitly chosen local browser mode via upstream auto-detection.
        switch mode {
        case .realProfile:
            return BrowserConfigPatch(
                headed: false,
                useRealProfile: true,
                userDataDir: "",
                engine: resetLightpanda,
                cloudProvider: "local",
                botDesktopAutoStart: false
            )
        case .dedicated:
            let keptDir = existing?.userDataDir.isEmpty == false ? existing!.userDataDir : Self.defaultPersistentProfileDir
            return BrowserConfigPatch(
                headed: false,
                useRealProfile: false,
                userDataDir: keptDir,
                engine: resetLightpanda,
                cloudProvider: "local",
                botDesktopAutoStart: false
            )
        case .botBrowser:
            // Clear Hermie's dedicated path when switching to Bot Browser so Bot Screen's own
            // `bot-desktop/browser-profile` is used, while preserving any custom user path.
            let clearHermieDir: String? = (existing?.userDataDir == Self.defaultPersistentProfileDir) ? "" : nil
            return BrowserConfigPatch(
                headed: true,
                useRealProfile: false,
                userDataDir: clearHermieDir,
                engine: resetLightpanda,
                cloudProvider: "local",
                botDesktopAutoStart: true
            )
        case .persistentHeadless:
            let keptDir = existing?.userDataDir.isEmpty == false ? existing!.userDataDir : Self.defaultPersistentProfileDir
            return BrowserConfigPatch(
                headed: false,
                useRealProfile: false,
                userDataDir: keptDir,
                engine: resetLightpanda,
                cloudProvider: "local",
                botDesktopAutoStart: false
            )
        case .headless:
            return BrowserConfigPatch(
                headed: false,
                useRealProfile: false,
                userDataDir: "",
                engine: resetLightpanda,
                cloudProvider: "local",
                botDesktopAutoStart: false
            )
        case .custom:
            return BrowserConfigPatch()
        }
    }

    private struct SaveOutcome {
        let failed: [String]
        let secondaryClearedBackend: Bool
    }

    /// Applies a browser mode to `default` first, then reads and patches each active secondary bot
    /// profile individually (preserving per-bot custom paths, skipping bots with custom CDP/cloud
    /// overrides, and stopping their Bot Screen if moving to a non-screen mode).
    private func saveAcrossProfiles(
        mode: Mode,
        primaryPatch: BrowserConfigPatch,
        stopScreens: Bool,
        transport: any BrowserSettingsTransport
    ) async throws -> SaveOutcome {
        try await transport.saveBrowserConfig(primaryPatch, profile: nil)
        let extras = secondaryProfiles()
        var failed: [String] = []
        var secondaryClearedBackend = false
        for slug in extras {
            do {
                let botEnv = try await transport.browserEnvironment(profile: slug)
                // Respect per-bot custom external/cloud browser overrides rather than clobbering them.
                if botEnv.effectiveCDPDisplay != nil || botEnv.config.hasRemoteCloudProvider {
                    continue
                }
                if initialHeadedByProfile[slug] == nil {
                    initialHeadedByProfile[slug] = botEnv.config.headed
                }
                let botPatch = patchForMode(mode, existing: botEnv.config)
                try await transport.saveBrowserConfig(botPatch, profile: slug)
                if let newHeaded = botPatch.headed {
                    currentHeadedByProfile[slug] = newHeaded
                }
                if botEnv.config.usesLightpanda {
                    secondaryClearedBackend = true
                }
                if stopScreens, botEnv.desktop?.running == true {
                    _ = try await transport.stopBotDesktop(profile: slug)
                }
            } catch {
                failed.append(slug)
            }
        }
        return SaveOutcome(failed: failed, secondaryClearedBackend: secondaryClearedBackend)
    }

    private func secondaryProfiles() -> [String] {
        var seen = Set(["default"]).union(environment?.parkedProfiles ?? [])
        var result: [String] = []
        for slug in targetProfiles() + (environment?.profiles ?? []) {
            let clean = slug.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seen.insert(clean).inserted else { continue }
            result.append(clean)
        }
        return result
    }
}

extension RosterModel {
    /// Browser setup and status for the current gateway session (`loadCount`), reusing the same
    /// instance across reconnect recoveries so in-flight restarts and `needsRestart` stay intact.
    public func browserSettingsModel() -> BrowserSettingsModel {
        if let browserSettings, browserSettings.isCurrentConnection { return browserSettings }
        browserCheckTask?.cancel()
        browserCheckTask = nil
        let generation = loadCount
        let made = BrowserSettingsModel(
            transportProvider: { [weak self] in
                guard let self, self.phase == .loaded, self.loadCount == generation else { return nil }
                return self.webClient
            },
            isLocalMac: isThisMac,
            targetProfiles: { [weak self] in self?.bots.map(\.name) ?? ["default"] }
        ) { [weak self] in
            guard let self else { return false }
            return self.phase == .loaded && self.loadCount == generation
        }
        browserSettings = made
        return made
    }

    /// Quietly loads browser capabilities in a roster-owned task (never blocking `BrowserWatch`
    /// and never cancelled by leaving a chat or a turn ending). Retries after transient failures.
    public func checkBrowserSetupIfNeeded() {
        guard phase == .loaded else { return }
        let model = browserSettingsModel()
        switch model.phase {
        case .loaded, .unsupported:
            return
        case .loading, .failed:
            break
        }
        guard browserCheckTask == nil else { return }
        browserCheckTask = Task { [weak self, weak model] in
            defer { self?.browserCheckTask = nil }
            guard let model else { return }
            await model.load()
        }
    }

    /// Non-nil when the loaded gateway is still on throwaway headless defaults and has no saved
    /// browser decision for its `installID`.
    public var browserPromptModel: BrowserSettingsModel? {
        guard phase == .loaded,
              let model = browserSettings,
              model.isCurrentConnection,
              model.shouldPromptOnBrowserUse
        else { return nil }
        return model
    }

    /// Applies the safe, isolated `Dedicated Bot Browser` (`hermie-browser`) default immediately
    /// after Hermie installs a fresh local Hermes on Mac — never touching personal browser logins
    /// and never overwriting an already-configured gateway.
    func applyFreshMacBrowserDefault() async {
        guard phase == .loaded, isThisMac, let client = webClient else { return }
        await Self.applyFreshMacBrowserDefault(using: client)
    }

    static func applyFreshMacBrowserDefault(using transport: any BrowserSettingsTransport) async {
        guard let env = try? await transport.browserEnvironment(profile: nil),
              env.canWriteConfig,
              !env.config.useRealProfile,
              env.config.userDataDir.isEmpty,
              !env.config.headed,
              !env.config.usesLightpanda,
              !env.config.hasRemoteCloudProvider,
              env.effectiveCDPDisplay == nil
        else { return }
        let patch = BrowserConfigPatch(
            headed: false,
            useRealProfile: false,
            userDataDir: BrowserSettingsModel.defaultPersistentProfileDir,
            cloudProvider: "local",
            botDesktopAutoStart: false
        )
        try? await transport.saveBrowserConfig(patch, profile: nil)
    }
}
