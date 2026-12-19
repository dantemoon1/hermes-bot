import AppKit
import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Settings → Browser on Mac: adapts to Mac/desktop, bare-metal Linux, Docker, and sandbox
/// hosts so bots use a real or persistent browser instead of stock throwaway headless defaults.
struct BrowserSettings: View {
    let roster: RosterModel
    let theme: Theme
    @Binding var model: BrowserSettingsModel?
    @State private var copiedTag: String?
    @State private var copyResetTask: Task<Void, Never>?
    @State private var sudoPassword = ""
    @State private var isConfirmingRestart = false

    private var server: String { roster.gatewayName ?? "your server" }
    private var connectionKey: String { "\(roster.phase == .loaded)-\(roster.loadCount)-\(roster.recoveries)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let model {
                content(model)
            } else if roster.phase != .loaded {
                note("Connect to a server to configure its browser.")
            } else {
                ProgressView().controlSize(.small)
            }
        }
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
            sudoSheet
        }
        .confirmationDialog("Restart Hermes?", isPresented: $isConfirmingRestart) {
            Button("Restart") { Task { await model?.restart() } }
        } message: {
            Text("Bots at work on \(server) are interrupted.")
        }
    }

    @ViewBuilder
    private func content(_ model: BrowserSettingsModel) -> some View {
        switch model.phase {
        case .loading:
            ProgressView().controlSize(.small)
        case .unsupported:
            note("This version of Hermes doesn't expose browser settings remotely.")
        case .failed(let problem):
            note(problem)
            pill("Try Again") { Task { await model.load() } }.padding(.top, 10)
        case .loaded:
            let owesRestart = model.needsRestart || model.isRestarting
            let showsPairedMac = model.supportsMacBrowserRouting && model.currentMode != .custom
            if owesRestart {
                card {
                    HStack {
                        Text(model.isRestarting ? "Restarting Hermes…" : "Restart Hermes to apply browser changes.")
                            .font(.system(size: 14))
                            .foregroundStyle(theme.text)
                        Spacer(minLength: 12)
                        if model.isRestarting {
                            ProgressView().controlSize(.small)
                        } else {
                            pill("Restart…", isEnabled: !model.isBusy) { isConfirmingRestart = true }
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 46)
                }
            }

            if showsPairedMac {
                pairedMacContent(model, first: !owesRestart)
            }

            let mainFirst = !owesRestart && !showsPairedMac
            if model.currentMode == .custom, let config = model.environment?.config {
                customContent(config, model: model, first: mainFirst)
            } else {
                switch model.hostKind {
                case .macOrDesktop:
                    macContent(model, first: mainFirst)
                case .linuxReady:
                    linuxReadyContent(model, first: mainFirst)
                case .linuxContainerNeedsImage:
                    containerContent(
                        model,
                        first: mainFirst,
                        image: BrowserSettingsModel.desktopDockerImage,
                        subtitle: "Docker containers don't include sudo. Switch your container image to enable the persistent bot browser:",
                        showMeanwhile: true
                    )
                case .linuxTerminalSandbox:
                    containerContent(
                        model,
                        first: mainFirst,
                        image: BrowserSettingsModel.sandboxDesktopDockerImage,
                        subtitle: model.desktopBlocker
                            ?? "This server runs its browser inside a terminal sandbox. Use the desktop sandbox image to enable the persistent bot browser:",
                        showMeanwhile: false
                    )
                case .linuxNeedsRootCommand:
                    rootCommandContent(model, first: mainFirst)
                case .linuxNeedsPackages:
                    linuxInstallContent(model, first: mainFirst)
                }
            }

            if model.isUsingLightpanda && model.currentMode != .custom && model.hostKind != .linuxTerminalSandbox {
                note("Currently using Lightpanda. Choose a mode to switch back to Chromium.").padding(.top, 10)
            }

            if !model.canWriteConfig {
                note("Browser settings are managed by this server's administrator.").padding(.top, 10)
            }

            if let problem = model.problem {
                Text(problem)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .padding(.top, 10)
                    .padding(.leading, 2)
            }
        }
    }

    @ViewBuilder
    private func pairedMacContent(_ model: BrowserSettingsModel, first: Bool) -> some View {
        section("Paired Mac", first: first)
        card {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Use Paired Mac When Awake")
                        .font(.system(size: 14))
                        .foregroundStyle(theme.text)
                    subtitle(model.macBrowserSubtitle)
                }
                Spacer(minLength: 12)
                if model.isSavingMacRouting {
                    ProgressView().controlSize(.small)
                } else {
                    Toggle("Use Paired Mac When Awake", isOn: Binding(
                        get: { model.macBrowserRoutingEnabled },
                        set: { enabled in Task { await model.setMacBrowserRouting(enabled) } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(theme.unread)
                    .disabled(model.isBusy)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder
    private func customContent(_ config: BrowserConfig, model: BrowserSettingsModel, first: Bool) -> some View {
        let cdpDisplay = model.environment?.effectiveCDPDisplay
        let hasCloud = config.hasRemoteCloudProvider
        section("Browser", first: first)
        card {
            if hasCloud {
                HStack {
                    Text("Cloud Browser")
                        .font(.system(size: 14))
                        .foregroundStyle(theme.text)
                    Spacer(minLength: 12)
                    Text(config.cloudProvider)
                        .font(.system(size: 13))
                        .foregroundStyle(theme.secondaryText)
                    if cdpDisplay == nil, model.canWriteConfig {
                        if model.savingMode == .custom {
                            ProgressView().controlSize(.small)
                        } else {
                            pill("Use Managed Browser", isEnabled: !model.isBusy) {
                                Task { await model.switchToManagedBrowser() }
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            if let cdpDisplay {
                if hasCloud { hairline }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("External Browser")
                            .font(.system(size: 14))
                            .foregroundStyle(theme.text)
                        Text(cdpDisplay)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(theme.secondaryText)
                    }
                    Spacer(minLength: 12)
                    if model.canWriteConfig {
                        if model.savingMode == .custom {
                            ProgressView().controlSize(.small)
                        } else {
                            pill("Use Managed Browser", isEnabled: !model.isBusy) {
                                Task { await model.switchToManagedBrowser() }
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
        note(cdpDisplay != nil
             ? "Configured through an external CDP browser connection in Hermes."
             : "Configured through browser.cloud_provider in Hermes.").padding(.top, 8)
    }

    @ViewBuilder
    private func macContent(_ model: BrowserSettingsModel, first: Bool) -> some View {
        let canUseReal = model.environment?.realBrowserProfileAvailable == true
        section(model.macBrowserRoutingEnabled ? "Server Fallback" : "Mode", first: first)
        card {
            if canUseReal {
                modeRow(
                    mode: .realProfile,
                    title: model.realBrowserTitle,
                    subtitle: "Uses a snapshot of your Chrome, Brave, or Edge logins so fewer sites block bots.",
                    recommended: model.recommendedMode == .realProfile,
                    model: model
                )
                hairline
            }
            modeRow(
                mode: .dedicated,
                title: "Dedicated Bot Browser",
                subtitle: "Keeps one persistent profile and cookies separate from your personal browser.",
                recommended: model.recommendedMode == .dedicated,
                model: model
            )
            hairline
            modeRow(
                mode: .headless,
                title: "Fresh Headless",
                subtitle: "Clean throwaway browser every turn. More sites ask to verify you're human.",
                recommended: false,
                model: model
            )
        }
        if !canUseReal, let blocker = model.realProfileBlockerMessage {
            note(blocker).padding(.top, 8)
        } else if model.currentMode == .realProfile {
            note("Turning off \(model.realBrowserTitle) removes Hermes's browser snapshot.").padding(.top, 8)
        }
    }

    @ViewBuilder
    private func linuxReadyContent(_ model: BrowserSettingsModel, first: Bool) -> some View {
        section(model.macBrowserRoutingEnabled ? "Server Fallback" : "Mode", first: first)
        card {
            if model.isTerminalSandbox {
                if model.isUsingLightpanda {
                    modeRow(
                        mode: .botBrowser,
                        title: "Bot Browser",
                        subtitle: "Runs inside your terminal sandbox's desktop screen with persistent cookies.",
                        recommended: true,
                        model: model
                    )
                } else {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text("Bot Browser")
                                    .font(.system(size: 14))
                                    .foregroundStyle(theme.text)
                                recommendedBadge
                            }
                            subtitle("Runs inside your terminal sandbox's desktop screen with persistent cookies.")
                        }
                        Spacer(minLength: 12)
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(theme.unread)
                            .padding(.top, 2)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            } else {
                if model.environment?.realBrowserProfileAvailable == true {
                    modeRow(
                        mode: .realProfile,
                        title: model.realBrowserTitle,
                        subtitle: "Uses a snapshot of your Chrome, Brave, or Edge logins.",
                        recommended: false,
                        model: model
                    )
                    hairline
                }
                modeRow(
                    mode: .botBrowser,
                    title: "Bot Browser",
                    subtitle: "Windowed browser with saved cookies so logins persist and you can take control in chat.",
                    recommended: true,
                    model: model
                )
                hairline
                modeRow(
                    mode: .persistentHeadless,
                    title: "Persistent Headless",
                    subtitle: "Headless browser with saved cookies across turns.",
                    recommended: false,
                    model: model
                )
                hairline
                modeRow(
                    mode: .headless,
                    title: "Fresh Headless",
                    subtitle: "Clean throwaway browser every turn. More sites ask to verify you're human.",
                    recommended: false,
                    model: model
                )
            }
        }

        section("Browser Screen")
        card {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.isDesktopRunning ? "Active" : "Stopped")
                        .font(.system(size: 14))
                        .foregroundStyle(theme.text)
                    subtitle(model.isDesktopRunning
                             ? "Ready for bots."
                             : (model.willScreenAutoStart
                                ? "Starts automatically when a bot browses."
                                : "Off while using headless mode."))
                }
                Spacer(minLength: 12)
                if model.isTogglingScreen {
                    ProgressView().controlSize(.small)
                } else if model.isDesktopRunning || model.currentMode == .botBrowser || model.isTerminalSandbox {
                    pill(model.isDesktopRunning ? "Stop" : "Start",
                         isEnabled: !model.isBusy && (model.isDesktopRunning || model.desktopBlocker == nil)) {
                        Task { await model.toggleDesktopRunning() }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        if let blocker = model.desktopBlocker {
            note(blocker).padding(.top, 8)
        }
    }

    @ViewBuilder
    private func containerContent(_ model: BrowserSettingsModel, first: Bool, image: String, subtitle text: String, showMeanwhile: Bool) -> some View {
        section("Bot Browser", first: first)
        card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("Switch to Desktop Image")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(theme.text)
                    recommendedBadge
                }
                subtitle(text)
                Text(image)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(theme.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    pill(copiedTag == image ? "Copied" : "Copy") { copy(image) }
                    if model.isRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        pill("Check Again", isEnabled: !model.isBusy) { Task { await model.load() } }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }

        if showMeanwhile {
            meanwhileContent(model)
        }
    }

    @ViewBuilder
    private func rootCommandContent(_ model: BrowserSettingsModel, first: Bool) -> some View {
        section("Bot Browser", first: first)
        card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("Install as Root")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(theme.text)
                    recommendedBadge
                }
                subtitle("This host doesn't have sudo. Run this command as root on \(server), or switch to the desktop container image:")
                if let rootCommand = model.rootInstallCommand {
                    HStack(spacing: 10) {
                        Text(rootCommand)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(theme.text)
                            .textSelection(.enabled)
                            .lineLimit(2)
                        Spacer(minLength: 8)
                        pill(copiedTag == rootCommand ? "Copied" : "Copy") { copy(rootCommand) }
                    }
                }
                Text(BrowserSettingsModel.desktopDockerImage)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(theme.secondaryText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    pill(copiedTag == BrowserSettingsModel.desktopDockerImage ? "Copied" : "Copy Image") {
                        copy(BrowserSettingsModel.desktopDockerImage)
                    }
                    pill("Check Again", isEnabled: !model.isBusy) { Task { await model.load() } }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }

        meanwhileContent(model)
    }

    @ViewBuilder
    private func linuxInstallContent(_ model: BrowserSettingsModel, first: Bool) -> some View {
        section("Bot Browser", first: first)
        card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("Set Up Bot Browser")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(theme.text)
                    recommendedBadge
                }
                subtitle("Installs Hermes's browser screen packages and turns on persistent windowed browsing so fewer sites block your bots.")
                HStack(spacing: 8) {
                    if model.isInstalling {
                        ProgressView().controlSize(.small)
                        Text(model.latestInstallLine ?? "Installing…")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(theme.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        pill("Install & Enable", isEnabled: !model.isBusy && model.canWriteConfig) {
                            Task { await model.installAndEnableBotBrowser() }
                        }
                        if let command = model.installCommand {
                            pill(copiedTag == command ? "Copied Command" : "Copy Command") { copy(command) }
                        }
                        pill("Check Again", isEnabled: !model.isBusy) { Task { await model.load() } }
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }

        meanwhileContent(model)
    }

    @ViewBuilder
    private func meanwhileContent(_ model: BrowserSettingsModel) -> some View {
        section("Meanwhile")
        card {
            modeRow(
                mode: .persistentHeadless,
                title: "Persistent Headless",
                subtitle: "Saves cookies across turns until Bot Browser is enabled.",
                recommended: false,
                model: model
            )
            hairline
            modeRow(
                mode: .headless,
                title: "Fresh Headless",
                subtitle: "Clean throwaway browser every turn. More sites ask to verify you're human.",
                recommended: false,
                model: model
            )
        }
    }

    private func modeRow(
        mode: BrowserSettingsModel.Mode,
        title: String,
        subtitle text: String,
        recommended: Bool,
        model: BrowserSettingsModel
    ) -> some View {
        let selected = model.currentMode == mode && !model.isUsingLightpanda
        let savingThis = model.savingMode == mode
        return WhenHovered { isHovered in
            Button {
                Task { await model.selectMode(mode) }
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(title)
                                .font(.system(size: 14))
                                .foregroundStyle(theme.text)
                            if recommended {
                                recommendedBadge
                            }
                        }
                        subtitle(text)
                    }
                    Spacer(minLength: 12)
                    if savingThis {
                        ProgressView().controlSize(.small)
                    } else if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(theme.unread)
                            .padding(.top, 2)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(isHovered && !model.isBusy && model.canWriteConfig ? theme.hover : .clear)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(model.isBusy || !model.canWriteConfig)
    }

    private var recommendedBadge: some View {
        Text("Recommended")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(theme.unread)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(theme.unread.opacity(0.14), in: Capsule())
    }

    private var sudoSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Host Password")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.text)
            Text("Used once with sudo on \(server) to install browser screen packages. Never saved.")
                .font(.system(size: 12))
                .foregroundStyle(theme.secondaryText)
            SecureField("Host password", text: $sudoPassword)
                .textFieldStyle(.roundedBorder)
                .onSubmit(submitSudo)
            HStack {
                Spacer()
                pill("Cancel", action: cancelSudo)
                pill("Continue", isEnabled: !sudoPassword.isEmpty, action: submitSudo)
            }
        }
        .padding(20)
        .frame(width: 340)
        .background(theme.canvas)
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
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedTag = text
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            copiedTag = nil
        }
    }

    private func subtitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(theme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(theme.secondaryText)
            .padding(.leading, 2)
    }

    private func section(_ title: String, first: Bool = false) -> some View {
        Text(title)
            .font(.system(size: 12))
            .foregroundStyle(theme.secondaryText)
            .padding(.top, first ? 0 : 22)
            .padding(.bottom, 8)
            .padding(.leading, 2)
    }

    private func card(@ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.bubbleEdge))
    }

    private var hairline: some View {
        theme.hairline.frame(height: 1).padding(.horizontal, 14)
    }

    private func pill(_ title: String, isEnabled: Bool = true, action: @escaping () -> Void) -> some View {
        WhenHovered { isHovered in
            Button(action: action) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(isEnabled ? theme.text : theme.secondaryText)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(isHovered && isEnabled ? theme.raisedHover : theme.raised, in: Capsule())
                    .overlay(Capsule().strokeBorder(theme.hairline))
            }
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .fixedSize()
    }
}
