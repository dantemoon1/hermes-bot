import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI
import UIKit

/// Settings → Browser on iPhone and iPad: adapts to Mac/desktop, bare-metal Linux, Docker,
/// and sandbox hosts so bots use a real or persistent browser instead of stock headless defaults.
struct PhoneBrowserSettings: View {
    let roster: RosterModel
    @Binding var model: BrowserSettingsModel?
    @State private var copiedTag: String?
    @State private var copyResetTask: Task<Void, Never>?
    @State private var sudoPassword = ""
    @State private var isConfirmingRestart = false
    @State private var isConfirmingClearPhoneBrowser = false
    @State private var isClearingPhoneBrowser = false
    @State private var phoneBrowserClearError: String?
    @Environment(\.colorScheme) private var scheme

    private var server: String { roster.gatewayName ?? "your server" }
    private var connectionKey: String { "\(roster.phase == .loaded)-\(roster.loadCount)-\(roster.recoveries)" }

    var body: some View {
        let theme = Theme(scheme)
        Form {
            if let model {
                content(model, theme)
            } else if roster.phase != .loaded {
                Section {
                    Text("Connect to a server to configure its browser.")
                        .foregroundStyle(theme.secondaryText)
                }
            } else {
                ProgressView()
            }
        }
        .settingsPage(theme)
        .navigationTitle("Browser")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: connectionKey) {
            guard roster.phase == .loaded else { model = nil; return }
            if model?.isCurrentConnection != true { model = roster.browserSettingsModel() }
            model?.setViewVisible(true)
            await model?.load()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, let model, model.supportsMacBrowserRouting, !model.isBusy else { continue }
                await model.load(clearProblem: false)
            }
        }
        .onAppear { model?.setViewVisible(true) }
        .onDisappear {
            copyResetTask?.cancel()
            copiedTag = nil
            sudoPassword = ""
            model?.setViewVisible(false)
        }
        .sheet(isPresented: Binding(
            get: { model?.isAskingSudoPassword == true },
            set: { if !$0 { cancelSudo() } }
        )) {
            sudoSheet(theme)
        }
        .confirmationDialog("Restart Hermes?", isPresented: $isConfirmingRestart, titleVisibility: .visible) {
            Button("Restart") { Task { await model?.restart() } }
        } message: {
            Text("Bots at work on \(server) are interrupted.")
        }
        .confirmationDialog(
            "Clear \(Device.name) Browser Data?",
            isPresented: $isConfirmingClearPhoneBrowser,
            titleVisibility: .visible
        ) {
            Button("Clear Data", role: .destructive) {
                guard let connections = roster.deviceConnections, !connections.isSample else { return }
                // Rotate to a fresh empty scopeKey if there is live or active-scope data; if we're only
                // retrying previously failed pending wipes while browsing is off, retry them directly.
                if connections.phoneBrowserEnabled
                    || !connections.phoneBrowserProfiles.isEmpty
                    || PhoneBrowserEngine.shared.hasActiveSessions(forScope: connections.scopeKey) {
                    _ = connections.rotatePhoneBrowserScope()
                }
                let pending = connections.pendingBrowserWipes
                phoneBrowserClearError = nil
                isClearingPhoneBrowser = true
                Task { @MainActor in
                    var anyFailed = false
                    for item in pending {
                        let failed = await PhoneBrowserEngine.shared.clearAllData(
                            scopeKey: item.scopeKey,
                            profiles: item.profiles
                        )
                        connections.finishPendingBrowserWipe(scopeKey: item.scopeKey, remainingProfiles: failed)
                        if !failed.isEmpty { anyFailed = true }
                    }
                    if anyFailed {
                        phoneBrowserClearError = "Signed out of all websites. Some cached files are still finishing removal — try clearing again if needed."
                    }
                    isClearingPhoneBrowser = false
                }
            }
        } message: {
            Text("Signs bots out of websites inside Hermie on this \(Device.name). Safari is unaffected.")
        }
    }

    @ViewBuilder
    private func content(_ model: BrowserSettingsModel, _ theme: Theme) -> some View {
        let localConnections: DeviceConnections? = {
            guard let c = roster.deviceConnections, !c.isSample else { return nil }
            return c
        }()
        let hasLocalPhoneBrowserData: Bool = {
            guard let c = localConnections else { return false }
            return c.phoneBrowserEnabled
                || !c.phoneBrowserProfiles.isEmpty
                || !c.pendingBrowserWipes.isEmpty
                || PhoneBrowserEngine.shared.hasActiveSessions(forScope: c.scopeKey)
        }()

        switch model.phase {
        case .loading:
            Section { ProgressView() }
            if let connections = localConnections, hasLocalPhoneBrowserData {
                thisDeviceBrowserSection(connections, model: model, theme: theme)
            }
        case .unsupported:
            Section {
                Text("This version of Hermes doesn't expose browser settings remotely.")
                    .foregroundStyle(theme.secondaryText)
            }
            if let connections = localConnections, hasLocalPhoneBrowserData {
                thisDeviceBrowserSection(connections, model: model, theme: theme)
            }
        case .failed(let problem):
            Section {
                Button("Try Again") { Task { await model.load() } }
            } footer: {
                Text(problem)
            }
            if let connections = localConnections, hasLocalPhoneBrowserData {
                thisDeviceBrowserSection(connections, model: model, theme: theme)
            }
        case .loaded:
            if model.needsRestart || model.isRestarting {
                Section {
                    HStack {
                        Text(model.isRestarting ? "Restarting Hermes…" : "Restart Hermes to apply browser changes.")
                            .foregroundStyle(theme.text)
                        Spacer(minLength: 8)
                        if model.isRestarting {
                            ProgressView()
                        } else {
                            Button("Restart…") { isConfirmingRestart = true }
                                .disabled(model.isBusy)
                        }
                    }
                }
            }

            if model.supportsMacBrowserRouting && model.currentMode != .custom {
                pairedMacSection(model, theme)
            }

            if let connections = localConnections,
               (hasLocalPhoneBrowserData
                || (connections.gatewaySupportsPhoneBrowser && model.currentMode != .custom)) {
                thisDeviceBrowserSection(connections, model: model, theme: theme)
            }

            if model.currentMode == .custom, let config = model.environment?.config {
                customSection(config, model: model, theme: theme)
            } else {
                switch model.hostKind {
                case .macOrDesktop:
                    macSections(model, theme)
                case .linuxReady:
                    linuxReadySections(model, theme)
                case .linuxContainerNeedsImage:
                    containerSections(
                        model, theme,
                        image: BrowserSettingsModel.desktopDockerImage,
                        subtitle: "Docker containers don't include sudo. Switch your container image to enable the persistent bot browser:",
                        showMeanwhile: true
                    )
                case .linuxTerminalSandbox:
                    containerSections(
                        model, theme,
                        image: BrowserSettingsModel.sandboxDesktopDockerImage,
                        subtitle: model.desktopBlocker
                            ?? "This server runs its browser inside a terminal sandbox. Use the desktop sandbox image to enable the persistent bot browser:",
                        showMeanwhile: false
                    )
                case .linuxNeedsRootCommand:
                    rootCommandSections(model, theme)
                case .linuxNeedsPackages:
                    linuxInstallSections(model, theme)
                }
            }

            if model.isUsingLightpanda && model.currentMode != .custom && model.hostKind != .linuxTerminalSandbox {
                Section {
                    Text("Currently using Lightpanda. Choose a mode to switch back to Chromium.")
                        .font(.footnote)
                        .foregroundStyle(theme.secondaryText)
                }
            }

            if !model.canWriteConfig {
                Section {
                    Text("Browser settings are managed by this server's administrator.")
                        .font(.footnote)
                        .foregroundStyle(theme.secondaryText)
                }
            }

            if let problem = model.problem {
                Section {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    @ViewBuilder
    private func pairedMacSection(_ model: BrowserSettingsModel, _ theme: Theme) -> some View {
        Section {
            HStack(spacing: 12) {
                Toggle("Use Paired Mac When Awake", isOn: Binding(
                    get: { model.macBrowserRoutingEnabled },
                    set: { enabled in Task { await model.setMacBrowserRouting(enabled) } }
                ))
                .tint(theme.unread)
                .disabled(model.isBusy)
                if model.isSavingMacRouting {
                    ProgressView()
                        .controlSize(.small)
                }
            }
        } header: {
            Text("Paired Mac")
        } footer: {
            Text(model.macBrowserSubtitle)
        }
    }

    @ViewBuilder
    private func thisDeviceBrowserSection(
        _ connections: DeviceConnections,
        model: BrowserSettingsModel,
        theme: Theme
    ) -> some View {
        let hasStoredData = connections.phoneBrowserEnabled
            || !connections.phoneBrowserProfiles.isEmpty
            || !connections.pendingBrowserWipes.isEmpty
            || PhoneBrowserEngine.shared.hasActiveSessions(forScope: connections.scopeKey)
        Section {
            Toggle("Use This \(Device.name) While Open", isOn: Binding(
                get: { connections.phoneBrowserEnabled },
                set: { enabled in
                    phoneBrowserClearError = nil
                    connections.setPhoneBrowserEnabled(enabled)
                }
            ))
            .tint(theme.unread)

            if hasStoredData {
                Button(role: .destructive) {
                    isConfirmingClearPhoneBrowser = true
                } label: {
                    HStack {
                        Text("Clear Browser Data")
                        Spacer()
                        if isClearingPhoneBrowser {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
                .disabled(isClearingPhoneBrowser)
            }
            if let phoneBrowserClearError {
                Text(phoneBrowserClearError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("This \(Device.name)")
        } footer: {
            Text(
                model.macBrowserRoutingEnabled
                    ? "Used when no paired Mac is awake. Uses your cellular or Wi-Fi IP while Hermie stays on screen, and falls back to your server if you lock your \(Device.name) or switch apps. Separate from Safari."
                    : "Uses your cellular or Wi-Fi IP and built-in browser while Hermie stays on screen. Falls back to your server if you lock your \(Device.name) or switch apps. Separate from Safari."
            )
        }
    }

    @ViewBuilder
    private func customSection(_ config: BrowserConfig, model: BrowserSettingsModel, theme: Theme) -> some View {
        let cdpDisplay = model.environment?.effectiveCDPDisplay
        let hasCloud = config.hasRemoteCloudProvider
        Section {
            if hasCloud {
                LabeledContent("Cloud Browser") {
                    Text(config.cloudProvider)
                        .foregroundStyle(theme.secondaryText)
                }
            }
            if let cdpDisplay {
                LabeledContent("External Browser") {
                    Text(cdpDisplay)
                        .font(.footnote.monospaced())
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(1)
                }
            }
            if model.canWriteConfig && (cdpDisplay != nil || hasCloud) {
                Button {
                    Task { await model.switchToManagedBrowser() }
                } label: {
                    HStack {
                        Text("Use Managed Browser Instead")
                        Spacer()
                        if model.savingMode == .custom { ProgressView() }
                    }
                }
                .disabled(model.isBusy)
            }
        } footer: {
            Text(cdpDisplay != nil
                 ? "Configured through an external CDP browser connection in Hermes."
                 : "Configured through browser.cloud_provider in Hermes.")
        }
    }

    @ViewBuilder
    private func macSections(_ model: BrowserSettingsModel, _ theme: Theme) -> some View {
        let canUseReal = model.environment?.realBrowserProfileAvailable == true
        Section {
            if canUseReal {
                modeRow(
                    mode: .realProfile,
                    title: model.realBrowserTitle,
                    subtitle: "Uses a snapshot of your Chrome, Brave, or Edge logins so fewer sites block bots.",
                    recommended: model.recommendedMode == .realProfile,
                    model: model,
                    theme: theme
                )
            }
            modeRow(
                mode: .dedicated,
                title: "Dedicated Bot Browser",
                subtitle: "Keeps one persistent profile and cookies separate from your personal browser.",
                recommended: model.recommendedMode == .dedicated,
                model: model,
                theme: theme
            )
            modeRow(
                mode: .headless,
                title: "Fresh Headless",
                subtitle: "Clean throwaway browser every turn. More sites ask to verify you're human.",
                recommended: false,
                model: model,
                theme: theme
            )
        } header: {
            Text(model.macBrowserRoutingEnabled ? "Server Fallback" : "Mode")
        } footer: {
            if !canUseReal, let blocker = model.realProfileBlockerMessage {
                Text(blocker)
            } else if model.currentMode == .realProfile {
                Text("Turning off \(model.realBrowserTitle) removes Hermes's browser snapshot.")
            }
        }
    }

    @ViewBuilder
    private func linuxReadySections(_ model: BrowserSettingsModel, _ theme: Theme) -> some View {
        Section {
            if model.isTerminalSandbox {
                if model.isUsingLightpanda {
                    modeRow(
                        mode: .botBrowser,
                        title: "Bot Browser",
                        subtitle: "Runs inside your terminal sandbox's desktop screen with persistent cookies.",
                        recommended: true,
                        model: model,
                        theme: theme
                    )
                } else {
                    LabeledContent {
                        Image(systemName: "checkmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(theme.unread)
                            .accessibilityHidden(true)
                    } label: {
                        HStack(spacing: 6) {
                            Text("Bot Browser")
                            recommendedBadge(theme)
                        }
                        Text("Runs inside your terminal sandbox's desktop screen with persistent cookies.")
                    }
                }
            } else {
                if model.environment?.realBrowserProfileAvailable == true {
                    modeRow(
                        mode: .realProfile,
                        title: model.realBrowserTitle,
                        subtitle: "Uses a snapshot of your Chrome, Brave, or Edge logins.",
                        recommended: false,
                        model: model,
                        theme: theme
                    )
                }
                modeRow(
                    mode: .botBrowser,
                    title: "Bot Browser",
                    subtitle: "Windowed browser with saved cookies so logins persist and you can take control in chat.",
                    recommended: true,
                    model: model,
                    theme: theme
                )
                modeRow(
                    mode: .persistentHeadless,
                    title: "Persistent Headless",
                    subtitle: "Headless browser with saved cookies across turns.",
                    recommended: false,
                    model: model,
                    theme: theme
                )
                modeRow(
                    mode: .headless,
                    title: "Fresh Headless",
                    subtitle: "Clean throwaway browser every turn. More sites ask to verify you're human.",
                    recommended: false,
                    model: model,
                    theme: theme
                )
            }
        } header: {
            Text(model.macBrowserRoutingEnabled ? "Server Fallback" : "Mode")
        }

        Section {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.isDesktopRunning ? "Active" : "Stopped")
                        .foregroundStyle(theme.text)
                    Text(model.isDesktopRunning
                         ? "Ready for bots."
                         : (model.willScreenAutoStart
                            ? "Starts automatically when a bot browses."
                            : "Off while using headless mode."))
                        .font(.footnote)
                        .foregroundStyle(theme.secondaryText)
                }
                Spacer(minLength: 8)
                if model.isTogglingScreen {
                    ProgressView()
                } else if model.isDesktopRunning || model.currentMode == .botBrowser || model.isTerminalSandbox {
                    Button(model.isDesktopRunning ? "Stop" : "Start") {
                        Task { await model.toggleDesktopRunning() }
                    }
                    .disabled(model.isBusy || (!model.isDesktopRunning && model.desktopBlocker != nil))
                }
            }
        } header: {
            Text("Browser Screen")
        } footer: {
            if let blocker = model.desktopBlocker {
                Text(blocker)
            }
        }
    }

    @ViewBuilder
    private func containerSections(_ model: BrowserSettingsModel, _ theme: Theme, image: String, subtitle: String, showMeanwhile: Bool) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("Switch to Desktop Image")
                        .font(.headline)
                        .foregroundStyle(theme.text)
                    recommendedBadge(theme)
                }
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(theme.secondaryText)
            }
            .padding(.vertical, 2)

            HStack(spacing: 10) {
                Text(image)
                    .font(.footnote.monospaced())
                    .foregroundStyle(theme.text)
                    .textSelection(.enabled)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Button(copiedTag == image ? "Copied" : "Copy") {
                    copy(image)
                }
                .font(.subheadline.weight(.medium))
            }

            Button {
                Task { await model.load() }
            } label: {
                HStack {
                    Text("Check Again")
                    Spacer()
                    if model.isRefreshing { ProgressView() }
                }
            }
            .disabled(model.isBusy || model.isRefreshing)
        } header: {
            Text("Bot Browser")
        }

        if showMeanwhile {
            meanwhileSection(model, theme)
        }
    }

    @ViewBuilder
    private func rootCommandSections(_ model: BrowserSettingsModel, _ theme: Theme) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("Install as Root")
                        .font(.headline)
                        .foregroundStyle(theme.text)
                    recommendedBadge(theme)
                }
                Text("This host doesn't have sudo. Run this command as root on \(server), or switch to the desktop container image:")
                    .font(.subheadline)
                    .foregroundStyle(theme.secondaryText)
            }
            .padding(.vertical, 2)

            if let rootCommand = model.rootInstallCommand {
                HStack(spacing: 10) {
                    Text(rootCommand)
                        .font(.caption.monospaced())
                        .foregroundStyle(theme.text)
                        .lineLimit(3)
                    Spacer(minLength: 8)
                    Button(copiedTag == rootCommand ? "Copied" : "Copy") {
                        copy(rootCommand)
                    }
                    .font(.subheadline.weight(.medium))
                }
            }

            HStack(spacing: 10) {
                Text(BrowserSettingsModel.desktopDockerImage)
                    .font(.footnote.monospaced())
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button(copiedTag == BrowserSettingsModel.desktopDockerImage ? "Copied" : "Copy Image") {
                    copy(BrowserSettingsModel.desktopDockerImage)
                }
                .font(.footnote.weight(.medium))
            }

            Button("Check Again") { Task { await model.load() } }
                .disabled(model.isBusy)
        } header: {
            Text("Bot Browser")
        }

        meanwhileSection(model, theme)
    }

    @ViewBuilder
    private func linuxInstallSections(_ model: BrowserSettingsModel, _ theme: Theme) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("Set Up Bot Browser")
                        .font(.headline)
                        .foregroundStyle(theme.text)
                    recommendedBadge(theme)
                }
                Text("Installs Hermes's browser screen packages and turns on persistent windowed browsing so fewer sites block your bots.")
                    .font(.subheadline)
                    .foregroundStyle(theme.secondaryText)
            }
            .padding(.vertical, 2)

            Button {
                Task { await model.installAndEnableBotBrowser() }
            } label: {
                HStack {
                    Text(model.isInstalling ? "Installing…" : "Install & Enable")
                        .fontWeight(.medium)
                    Spacer()
                    if model.isInstalling { ProgressView() }
                }
            }
            .disabled(model.isBusy || !model.canWriteConfig)

            if let command = model.installCommand {
                Button(copiedTag == command ? "Copied Command" : "Copy Install Command") {
                    copy(command)
                }
                .foregroundStyle(theme.secondaryText)
            }

            if !model.isInstalling {
                Button("Check Again") { Task { await model.load() } }
                    .foregroundStyle(theme.secondaryText)
                    .disabled(model.isBusy)
            }
        } header: {
            Text("Bot Browser")
        } footer: {
            if model.isInstalling, let line = model.latestInstallLine {
                Text(line)
                    .font(.caption.monospaced())
            }
        }

        meanwhileSection(model, theme)
    }

    @ViewBuilder
    private func meanwhileSection(_ model: BrowserSettingsModel, _ theme: Theme) -> some View {
        Section {
            modeRow(
                mode: .persistentHeadless,
                title: "Persistent Headless",
                subtitle: "Saves cookies across turns until Bot Browser is enabled.",
                recommended: false,
                model: model,
                theme: theme
            )
            modeRow(
                mode: .headless,
                title: "Fresh Headless",
                subtitle: "Clean throwaway browser every turn. More sites ask to verify you're human.",
                recommended: false,
                model: model,
                theme: theme
            )
        } header: {
            Text("Meanwhile")
        }
    }

    private func modeRow(
        mode: BrowserSettingsModel.Mode,
        title: String,
        subtitle: String,
        recommended: Bool,
        model: BrowserSettingsModel,
        theme: Theme
    ) -> some View {
        let selected = model.currentMode == mode && !model.isUsingLightpanda
        let savingThis = model.savingMode == mode
        return Button {
            Task { await model.selectMode(mode) }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title)
                            .foregroundStyle(theme.text)
                        if recommended {
                            recommendedBadge(theme)
                        }
                    }
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(theme.secondaryText)
                }
                Spacer(minLength: 8)
                if savingThis {
                    ProgressView()
                        .controlSize(.small)
                } else if selected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(theme.unread)
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(model.isBusy || !model.canWriteConfig)
    }

    private func recommendedBadge(_ theme: Theme) -> some View {
        Text("Recommended")
            .font(.caption.weight(.semibold))
            .foregroundStyle(theme.unread)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(theme.unread.opacity(0.14), in: Capsule())
    }

    private func sudoSheet(_ theme: Theme) -> some View {
        NavigationStack {
            Form {
                Section {
                    // Omit textContentType(.password) so iOS AutoFill never offers to save the host sudo password.
                    SecureField("Host password", text: $sudoPassword)
                        .submitLabel(.done)
                        .onSubmit(submitSudo)
                } footer: {
                    Text("Used once with sudo on \(server) to install browser screen packages. Never saved.")
                }
            }
            .settingsPage(theme)
            .navigationTitle("Host Password")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: cancelSudo)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Continue", action: submitSudo)
                        .disabled(sudoPassword.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func submitSudo() {
        let value = sudoPassword
        sudoPassword = ""
        model?.submitSudoPassword(value)
    }

    private func cancelSudo() {
        sudoPassword = ""
        model?.cancelPendingSudo()
    }

    private func copy(_ text: String) {
        UIPasteboard.general.string = text
        copiedTag = text
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            copiedTag = nil
        }
    }
}
