import Foundation

/// Status of Hermes's Linux Bot Screen (`display.status` / `display.start` / `display.stop`),
/// which hosts the headed Chromium browser on Linux and Docker gateways.
public struct BotDesktopStatus: Sendable, Equatable {
    public let profile: String
    /// True on Linux hosts where Hermes can run a Bot Screen; false on macOS and Windows.
    public let supported: Bool
    /// True when the Xvnc and desktop packages are installed on the host.
    public let installed: Bool
    public let missing: [String]
    public let running: Bool
    public let display: String?
    public let geometry: String?
    public let installCommand: String?
    /// Headed Chromium binary Hermes will launch on this screen, if one is available.
    public let browser: String?
    /// Why starting the screen would refuse right now (for example, low free memory or missing sandbox image).
    public let blocker: String?
    /// `"gateway"` or `"terminal:<backend>"`.
    public let placement: String
    public let memoryAvailableMB: Int?
    public let memoryLimitMB: Int?

    public init(
        profile: String = "default",
        supported: Bool,
        installed: Bool,
        missing: [String] = [],
        running: Bool = false,
        display: String? = nil,
        geometry: String? = nil,
        installCommand: String? = nil,
        browser: String? = nil,
        blocker: String? = nil,
        placement: String = "gateway",
        memoryAvailableMB: Int? = nil,
        memoryLimitMB: Int? = nil
    ) {
        self.profile = profile
        self.supported = supported
        self.installed = installed
        self.missing = missing
        self.running = running
        self.display = display
        self.geometry = geometry
        self.installCommand = installCommand
        self.browser = browser
        self.blocker = blocker
        self.placement = placement
        self.memoryAvailableMB = memoryAvailableMB
        self.memoryLimitMB = memoryLimitMB
    }

    init?(json: JSONValue) {
        guard case .object = json,
              case .bool(let supported)? = json["supported"],
              case .bool(let installed)? = json["installed"]
        else { return nil }
        let missing: [String] = if case .array(let items)? = json["missing"] {
            items.compactMap(\.stringValue)
        } else {
            []
        }
        func nonEmpty(_ key: String) -> String? {
            guard let text = json[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            return text
        }
        self.init(
            profile: nonEmpty("profile") ?? "default",
            supported: supported,
            installed: installed,
            missing: missing,
            running: json["running"] == .bool(true),
            display: nonEmpty("display"),
            geometry: nonEmpty("geometry"),
            installCommand: nonEmpty("install_command"),
            browser: nonEmpty("browser"),
            blocker: nonEmpty("blocker"),
            placement: nonEmpty("placement") ?? "gateway",
            memoryAvailableMB: json["memory_available_mb"]?.intValue,
            memoryLimitMB: json["memory_limit_mb"]?.intValue
        )
    }

    /// True when the screen belongs inside a separate terminal sandbox rather than on the gateway host.
    public var isInTerminalSandbox: Bool {
        placement.hasPrefix("terminal:")
    }
}

/// The browser and Bot Screen settings stored in Hermes's `config.yaml`.
public struct BrowserConfig: Sendable, Equatable {
    public let headed: Bool
    public let useRealProfile: Bool
    public let userDataDir: String
    public let engine: String
    public let cdpURL: String
    public let cloudProvider: String
    public let botDesktopAutoStart: Bool
    public let botDesktopPlacement: String

    public init(
        headed: Bool = false,
        useRealProfile: Bool = false,
        userDataDir: String = "",
        engine: String = "auto",
        cdpURL: String = "",
        cloudProvider: String = "",
        botDesktopAutoStart: Bool = false,
        botDesktopPlacement: String = "auto"
    ) {
        self.headed = headed
        self.useRealProfile = useRealProfile
        self.userDataDir = userDataDir
        self.engine = engine
        self.cdpURL = cdpURL
        self.cloudProvider = cloudProvider
        self.botDesktopAutoStart = botDesktopAutoStart
        self.botDesktopPlacement = botDesktopPlacement
    }

    init(config: JSONValue) {
        let browser = config["browser"]
        let desktop = config["bot_desktop"]
        self.init(
            headed: browser?["headed"] == .bool(true),
            useRealProfile: browser?["use_real_profile"] == .bool(true),
            userDataDir: browser?["user_data_dir"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            engine: browser?["engine"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "auto",
            cdpURL: browser?["cdp_url"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            cloudProvider: browser?["cloud_provider"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            botDesktopAutoStart: desktop?["auto_start"] == .bool(true),
            botDesktopPlacement: desktop?["placement"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "auto"
        )
    }

    /// True when a remote cloud browser backend is configured.
    /// Upstream `hermes tools` writes `cloud_provider: "local"` for local browsing, which is NOT cloud.
    public var hasRemoteCloudProvider: Bool {
        let normalized = cloudProvider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !normalized.isEmpty && normalized != "local"
    }

    /// True when `browser.engine` is set to Lightpanda instead of Chromium.
    public var usesLightpanda: Bool {
        engine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "lightpanda"
    }

    /// Safe host-only display of a CDP URL with userinfo, path, query, and fragments stripped
    /// so embedded credentials or tokens never appear in the UI.
    public static func redactCDPURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let parts = URLComponents(string: trimmed), let host = parts.host, !host.isEmpty else {
            return "Configured"
        }
        let scheme = parts.scheme.map { "\($0)://" } ?? ""
        let port = parts.port.map { ":\($0)" } ?? ""
        return "\(scheme)\(host)\(port)"
    }

    /// True when `raw` points at Hermie's own loopback Mac browser CDP tunnel rather than
    /// a user-configured external CDP browser.
    public static func isHermieMacTunnelCDPURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: trimmed),
              let scheme = parts.scheme?.lowercased(), (scheme == "ws" || scheme == "wss"),
              let host = parts.host?.lowercased(),
              (host == "127.0.0.1" || host == "localhost" || host == "::1"),
              parts.port != nil,
              parts.user == nil
        else { return false }
        return parts.path.hasPrefix("/devtools/browser/hermie-mac-")
    }

    public var redactedCDPDisplay: String? {
        Self.redactCDPURL(cdpURL)
    }
}

/// One awake paired Mac registered with `plugin.hermie-device.mac_browser`.
public struct MacBrowserHostInfo: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    /// `"dedicated"` (isolated Mac bot profile) or `"real_profile"` (opt-in personal browser snapshot).
    public let mode: String
    public let browserName: String
    public let running: Bool
    public let available: Bool
    public let lastError: String

    public init(
        id: String,
        name: String,
        mode: String = "dedicated",
        browserName: String = "",
        running: Bool = false,
        available: Bool = true,
        lastError: String = ""
    ) {
        self.id = id
        self.name = name
        self.mode = mode
        self.browserName = browserName
        self.running = running
        self.available = available
        self.lastError = lastError
    }

    init?(json: JSONValue) {
        guard let id = json["id"]?.stringValue, !id.isEmpty,
              let name = json["name"]?.stringValue, !name.isEmpty else { return nil }
        let browserName = json["browser_name"]?.stringValue ?? ""
        let available: Bool = if case .bool(let flag)? = json["available"] {
            flag
        } else {
            !browserName.isEmpty
        }
        self.init(
            id: id,
            name: name,
            mode: json["mode"]?.stringValue ?? "dedicated",
            browserName: browserName,
            running: json["running"] == .bool(true),
            available: available,
            lastError: json["last_error"]?.stringValue ?? ""
        )
    }
}

/// Gateway-wide status of paired-Mac browser routing (`plugin.hermie-device.mac_browser`).
public struct MacBrowserRoutingStatus: Sendable, Equatable {
    public let enabled: Bool
    public let active: Bool
    public let activeMac: String?
    public let activeMode: String?
    public let activeRunning: Bool
    public let lastError: String
    public let macs: [MacBrowserHostInfo]

    public init(
        enabled: Bool,
        active: Bool = false,
        activeMac: String? = nil,
        activeMode: String? = nil,
        activeRunning: Bool = false,
        lastError: String = "",
        macs: [MacBrowserHostInfo] = []
    ) {
        self.enabled = enabled
        self.active = active
        self.activeMac = activeMac
        self.activeMode = activeMode
        self.activeRunning = activeRunning
        self.lastError = lastError
        self.macs = macs
    }

    init?(json: JSONValue) {
        guard json["ok"] == .bool(true), case .bool(let enabled)? = json["enabled"] else { return nil }
        let macs: [MacBrowserHostInfo] = if case .array(let items)? = json["macs"] {
            items.compactMap(MacBrowserHostInfo.init(json:))
        } else {
            []
        }
        let activeMac = json["active_mac"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let activeMode = json["active_mode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.init(
            enabled: enabled,
            active: json["active"] == .bool(true),
            activeMac: activeMac,
            activeMode: activeMode,
            activeRunning: json["active_running"] == .bool(true),
            lastError: json["last_error"]?.stringValue ?? "",
            macs: macs
        )
    }
}

/// Partial update merged into Hermes's `config.yaml` via `PUT /api/config`.
/// Only non-nil fields are sent so unrelated settings remain untouched.
public struct BrowserConfigPatch: Sendable, Equatable {
    public var headed: Bool?
    public var useRealProfile: Bool?
    public var userDataDir: String?
    public var engine: String?
    public var cdpURL: String?
    public var cloudProvider: String?
    public var botDesktopAutoStart: Bool?

    public init(
        headed: Bool? = nil,
        useRealProfile: Bool? = nil,
        userDataDir: String? = nil,
        engine: String? = nil,
        cdpURL: String? = nil,
        cloudProvider: String? = nil,
        botDesktopAutoStart: Bool? = nil
    ) {
        self.headed = headed
        self.useRealProfile = useRealProfile
        self.userDataDir = userDataDir
        self.engine = engine
        self.cdpURL = cdpURL
        self.cloudProvider = cloudProvider
        self.botDesktopAutoStart = botDesktopAutoStart
    }

    var body: JSONValue {
        var config: [String: JSONValue] = [:]
        var browser: [String: JSONValue] = [:]
        if let headed { browser["headed"] = .bool(headed) }
        if let useRealProfile { browser["use_real_profile"] = .bool(useRealProfile) }
        if let userDataDir { browser["user_data_dir"] = .string(userDataDir) }
        if let engine { browser["engine"] = .string(engine) }
        if let cdpURL { browser["cdp_url"] = .string(cdpURL) }
        if let cloudProvider { browser["cloud_provider"] = .string(cloudProvider) }
        if !browser.isEmpty { config["browser"] = .object(browser) }

        var desktop: [String: JSONValue] = [:]
        if let botDesktopAutoStart { desktop["auto_start"] = .bool(botDesktopAutoStart) }
        if !desktop.isEmpty { config["bot_desktop"] = .object(desktop) }

        return .object(["config": .object(config)])
    }
}

/// Combined browser configuration and host capabilities read from the gateway.
public struct BrowserEnvironment: Sendable, Equatable {
    public let config: BrowserConfig
    /// Nil on older gateways that do not expose `display.status`.
    public let desktop: BotDesktopStatus?
    /// Live external CDP endpoint reported by `browser.manage(action: "status")` (for example,
    /// from `/browser connect` or `BROWSER_CDP_URL`), redacted to host-only.
    public let liveCDPDisplay: String?
    /// True when the gateway host has a supported default Chromium browser whose profile can be snapshotted.
    public let realBrowserProfileAvailable: Bool
    /// Raw upstream blocker code (`no_default_browser`, `no_profile`) or reason, if reported.
    public let realBrowserProfileBlocker: String?
    /// False on externally managed installs such as Docker images.
    public let canUpdateHermes: Bool
    /// False on package-managed installs where `PUT /api/config` refuses writes (`config_unset == []`).
    public let canWriteConfig: Bool
    /// True when the Hermes gateway process is running alongside the dashboard.
    public let gatewayRunning: Bool
    /// Active (non-parked) profile slugs reported by `/api/status`.
    public let profiles: [String]
    /// Parked profile slugs reported by `/api/status` that must not be mutated by bulk browser changes.
    public let parkedProfiles: Set<String>
    /// Nil when `hermie-device` is absent or predates `mac_browser` routing.
    public let macBrowser: MacBrowserRoutingStatus?

    public init(
        config: BrowserConfig,
        desktop: BotDesktopStatus? = nil,
        liveCDPDisplay: String? = nil,
        realBrowserProfileAvailable: Bool = false,
        realBrowserProfileBlocker: String? = nil,
        canUpdateHermes: Bool = true,
        canWriteConfig: Bool = true,
        gatewayRunning: Bool = false,
        profiles: [String] = [],
        parkedProfiles: Set<String> = [],
        macBrowser: MacBrowserRoutingStatus? = nil
    ) {
        self.config = config
        self.desktop = desktop
        self.liveCDPDisplay = liveCDPDisplay
        self.realBrowserProfileAvailable = realBrowserProfileAvailable
        self.realBrowserProfileBlocker = realBrowserProfileBlocker
        self.canUpdateHermes = canUpdateHermes
        self.canWriteConfig = canWriteConfig
        self.gatewayRunning = gatewayRunning
        self.profiles = profiles
        self.parkedProfiles = parkedProfiles
        self.macBrowser = macBrowser
    }

    /// Host-only display of either configured `browser.cdp_url` or a live connected CDP endpoint.
    public var effectiveCDPDisplay: String? {
        config.redactedCDPDisplay ?? liveCDPDisplay
    }
}

/// Outcome of `display.install` on a Linux gateway host.
public struct BotDesktopInstallResult: Sendable, Equatable {
    public static let noSudoExitCode = -2
    public static let cancelledExitCode = -1

    public let exitCode: Int
    public let status: BotDesktopStatus?
    /// True when Hermes reported exit code `-2` (`NO_SUDO`: host lacks `sudo`).
    public let needsRootOrContainerImage: Bool
    /// Last diagnostic line if the install failed.
    public let lastLogLine: String?

    public var succeeded: Bool { exitCode == 0 }
    public var wasCancelled: Bool { exitCode == Self.cancelledExitCode }

    public init(
        exitCode: Int,
        status: BotDesktopStatus? = nil,
        needsRootOrContainerImage: Bool = false,
        lastLogLine: String? = nil
    ) {
        self.exitCode = exitCode
        self.status = status
        self.needsRootOrContainerImage = needsRootOrContainerImage
        self.lastLogLine = lastLogLine
    }
}

extension GatewayClient {
    /// Reads the gateway's browser configuration, real-profile capability, live CDP override,
    /// and Linux Bot Screen status in parallel. Only explicit `GatewayError.unsupported` degrades
    /// `display.status` or `browser.manage`; transient failures and malformed replies propagate.
    public func browserEnvironment(profile: String? = nil) async throws -> BrowserEnvironment {
        var query: [String: String] = [:]
        if let profile, !profile.isEmpty { query["profile"] = profile }

        async let statusTask = sendHTTP("GET", "/api/status", query: query, profile: profile, as: "browser.status")
        async let configTask = sendHTTP("GET", "/api/config", query: query, profile: profile, as: "browser.config")
        async let desktopTask = botDesktopStatus(profile: profile)
        async let liveCDPTask: String? = {
            do {
                var fields: [String: JSONValue] = ["action": .string("status")]
                if let profile, !profile.isEmpty { fields["profile"] = .string(profile) }
                let reply = try await self.request("browser.manage", .object(fields))
                guard reply["connected"] == .bool(true), let url = reply["url"]?.stringValue else { return nil }
                if BrowserConfig.isHermieMacTunnelCDPURL(url) { return nil }
                return BrowserConfig.redactCDPURL(url)
            } catch {
                return nil
            }
        }()
        async let macBrowserTask: MacBrowserRoutingStatus? = profile == nil ? self.macBrowserStatus() : nil

        guard let configJSON = try await configTask else {
            throw GatewayError.unsupported(method: "config.get")
        }
        let statusJSON = try await statusTask
        let desktop = try await desktopTask
        let liveCDPDisplay = await liveCDPTask
        let macBrowser = await macBrowserTask

        let realAvailable = statusJSON?["real_browser_profile"] == .bool(true)
        let realBlocker = statusJSON?["real_browser_profile_blocker"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
        let canUpdate: Bool = if case .bool(let value)? = statusJSON?["can_update_hermes"] {
            value
        } else {
            true
        }
        // Upstream signals package-managed read-only configs with `config_unset: []`.
        // Remote Config reports `config_file_tooling: false` while still supporting `PUT /api/config`.
        let canWrite: Bool = if case .array(let unsettable)? = statusJSON?["config_unset"] {
            !unsettable.isEmpty
        } else {
            true
        }
        let gatewayRunning = statusJSON?["gateway_running"] == .bool(true)
        let parked: Set<String> = if case .array(let items)? = statusJSON?["parked_profiles"] {
            Set(items.compactMap(\.stringValue))
        } else {
            []
        }
        let profiles: [String] = if case .array(let items)? = statusJSON?["profiles"] {
            items.compactMap(\.stringValue).filter { !$0.isEmpty && !parked.contains($0) }
        } else {
            []
        }

        return BrowserEnvironment(
            config: BrowserConfig(config: configJSON),
            desktop: desktop,
            liveCDPDisplay: liveCDPDisplay,
            realBrowserProfileAvailable: realAvailable,
            realBrowserProfileBlocker: realBlocker,
            canUpdateHermes: canUpdate,
            canWriteConfig: canWrite,
            gatewayRunning: gatewayRunning,
            profiles: profiles,
            parkedProfiles: parked,
            macBrowser: macBrowser
        )
    }

    /// Queries `plugin.hermie-device.mac_browser` status on `default`, returning `nil` if unsupported or unreachable.
    public func macBrowserStatus() async -> MacBrowserRoutingStatus? {
        try? await fetchMacBrowserStatus()
    }

    /// Queries `plugin.hermie-device.mac_browser` status, throwing `GatewayError.unsupported` when
    /// the plugin/RPC is absent so callers can distinguish plugin removal from transient failures.
    public func fetchMacBrowserStatus() async throws -> MacBrowserRoutingStatus? {
        let reply = try await request(
            "plugin.hermie-device.mac_browser",
            .object(["profile": .string("default"), "action": .string("status")]),
            timeout: .seconds(5)
        )
        return MacBrowserRoutingStatus(json: reply)
    }

    /// Checks whether the gateway's `hermie-device` plugin advertises `mac_browser` support (0.13.0+).
    public func supportsMacBrowserPlugin() async -> Bool {
        do {
            let reply = try await request(
                "plugin.hermie-device.capabilities",
                .object(["profile": .string("default")]),
                timeout: .seconds(5)
            )
            return reply["ok"] == .bool(true) && reply["mac_browser"] == .bool(true)
        } catch {
            return false
        }
    }

    /// Enables or disables paired-Mac browser routing on the gateway (persisted immediately, no restart).
    public func setMacBrowserEnabled(_ enabled: Bool) async throws -> MacBrowserRoutingStatus {
        let reply = try await request(
            "plugin.hermie-device.mac_browser",
            .object([
                "profile": .string("default"),
                "action": .string("set_enabled"),
                "enabled": .bool(enabled),
            ]),
            timeout: .seconds(10)
        )
        guard let parsed = MacBrowserRoutingStatus(json: reply) else {
            throw GatewayError.unexpectedReply(method: "plugin.hermie-device.mac_browser")
        }
        return parsed
    }

    /// Returns the gateway's installation identifier, if known.
    public func gatewayInstallID() async -> String? {
        installID
    }

    /// Reads `display.status`, degrading only explicit `GatewayError.unsupported` to `nil`
    /// while propagating transient errors and malformed replies.
    func botDesktopStatus(profile: String? = nil) async throws -> BotDesktopStatus? {
        do {
            let params: JSONValue = if let profile, !profile.isEmpty {
                .object(["profile": .string(profile)])
            } else {
                .object([:])
            }
            let reply = try await request("display.status", params)
            guard let parsed = BotDesktopStatus(json: reply) else {
                throw GatewayError.unexpectedReply(method: "display.status")
            }
            return parsed
        } catch GatewayError.unsupported {
            return nil
        }
    }

    /// Saves a partial browser / Bot Screen configuration update via `PUT /api/config`.
    public func saveBrowserConfig(_ patch: BrowserConfigPatch, profile: String? = nil) async throws {
        var query: [String: String] = [:]
        if let profile, !profile.isEmpty { query["profile"] = profile }
        guard let answer = try await sendHTTP("PUT", "/api/config", query: query, body: patch.body, profile: profile, as: "config.save") else {
            throw GatewayError.unsupported(method: "config.save")
        }
        guard answer["ok"] != .bool(false) else {
            throw GatewayError.unexpectedReply(method: "config.save")
        }
    }

    /// Disconnects a live `/browser connect` CDP endpoint if one is attached.
    public func disconnectBrowserCDP(profile: String? = nil) async throws {
        var fields: [String: JSONValue] = ["action": .string("disconnect")]
        if let profile, !profile.isEmpty { fields["profile"] = .string(profile) }
        _ = try await request("browser.manage", .object(fields))
    }

    /// Starts the Linux Bot Screen for the default (or named) profile.
    public func startBotDesktop(profile: String? = nil) async throws -> BotDesktopStatus {
        let params: JSONValue = if let profile, !profile.isEmpty {
            .object(["profile": .string(profile)])
        } else {
            .object([:])
        }
        let reply = try await request("display.start", params, timeout: .seconds(60))
        guard let status = BotDesktopStatus(json: reply) else {
            throw GatewayError.unexpectedReply(method: "display.start")
        }
        return status
    }

    /// Stops the Linux Bot Screen for the default (or named) profile.
    public func stopBotDesktop(profile: String? = nil) async throws -> BotDesktopStatus {
        let params: JSONValue = if let profile, !profile.isEmpty {
            .object(["profile": .string(profile)])
        } else {
            .object([:])
        }
        let reply = try await request("display.stop", params, timeout: .seconds(30))
        guard let status = BotDesktopStatus(json: reply) else {
            throw GatewayError.unexpectedReply(method: "display.stop")
        }
        return status
    }

    /// Installs the Linux Bot Screen packages via `display.install`, streaming progress until
    /// `display.install.done` or `timeout`. Only while this call runs will `display.install.sudo`
    /// invoke `askSudoPassword` (and only over a trusted connection).
    public func installBotDesktop(
        profile: String? = nil,
        timeout: Duration = .seconds(900),
        askSudoPassword: @escaping @Sendable () async -> String?,
        onLog: @escaping @Sendable (String) -> Void
    ) async throws -> BotDesktopInstallResult {
        // Subscribe to events and register the scoped sudo handler BEFORE sending `display.install`
        // so a fast `display.install.sudo` or `display.install.done` can never race ahead of us.
        let stream = events()
        let registrationID = setDisplayInstallSudoHandler(askSudoPassword)
        defer { clearDisplayInstallSudoHandler(registrationID) }

        let params: JSONValue = if let profile, !profile.isEmpty {
            .object(["profile": .string(profile)])
        } else {
            .object([:])
        }
        let started = try await request("display.install", params, timeout: .seconds(30))
        let profileKey = started["profile_key"]?.stringValue?.nilIfEmpty
        if let profileKey {
            bindDisplayInstallSudoProfileKey(registrationID, profileKey: profileKey)
        }

        return try await withThrowingTaskGroup(of: BotDesktopInstallResult.self) { group in
            group.addTask {
                var lastLogLine: String?
                for await event in stream {
                    if let profileKey,
                       let eventKey = event.payload["profile_key"]?.stringValue?.nilIfEmpty,
                       eventKey != profileKey {
                        continue
                    }
                    if event.type == "display.install.log",
                       let line = event.payload["line"]?.stringValue {
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            lastLogLine = trimmed
                            onLog(trimmed)
                        }
                    } else if event.type == "display.install.done" {
                        let code = event.payload["code"]?.intValue ?? 1
                        let status = event.payload["status"].flatMap(BotDesktopStatus.init(json:))
                        return BotDesktopInstallResult(
                            exitCode: code,
                            status: status,
                            needsRootOrContainerImage: code == BotDesktopInstallResult.noSudoExitCode,
                            lastLogLine: lastLogLine
                        )
                    }
                }
                throw GatewayError.connectionLost("Connection closed during browser screen install.")
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw GatewayError.timedOut(method: "display.install")
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
