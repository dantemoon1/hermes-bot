import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// How the app looks: the system's way, or always light or dark.
enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark

    static let key = "appearance"
    var id: String { rawValue }

    var name: String {
        switch self {
        case .system: "Follow System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

/// Settings, shown over the window.
struct SettingsView: View {
    let roster: RosterModel
    private let updates = Updates.shared
    let close: () -> Void
    @AppStorage(Appearance.key) private var appearance = Appearance.system
    @AppStorage(AppIconChoice.key) private var appIcon = AppIconChoice.automatic
    @AppStorage(SentBubble.colorKey) private var takesBotColor = true
    @State private var page: SettingsPage
    /// Kept while Settings is open, so a restart owed is still shown after visiting another page.
    @State private var plugins: PluginsModel?
    @State private var browser: BrowserSettingsModel?
    @State private var isConfirmingSignOut = false
    @State private var showsPairing = false
    /// Read when Settings opens: the token comes from the Keychain.
    @State private var pairing = RosterModel.Pairing.nothing
    @State private var isConfirmingNeverAsk = false
    @State private var diagnosticsSnapshot: DiagnosticsSnapshot?
    private let telemetry = TelemetryModel.shared
    @State private var isNaming = false
    @State private var name = ""
    /// The name when its field opened.
    @State private var nameAtOpen = ""
    @FocusState private var isNamingFocused: Bool
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var scheme

    init(roster: RosterModel, page: SettingsPage = .server, close: @escaping () -> Void) {
        self.roster = roster
        _page = State(initialValue: page)
        self.close = close
    }

    var body: some View {
        let theme = Theme(scheme)
        HStack(spacing: 0) {
            sidebar(theme)
            theme.hairline.frame(width: 1)
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(page.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.text)
                    Spacer()
                    WhenHovered { isHovered in
                        Button(action: close) {
                            Image(systemName: "xmark")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(isHovered ? theme.text : theme.secondaryText)
                                .frame(width: 28, height: 28)
                                .background(theme.hover.opacity(isHovered ? 1 : 0), in: Circle())
                                .contentShape(Circle())
                        }
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Close")
                }
                .padding(.bottom, 4)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        switch page {
                        case .server: serverPage(theme)
                        case .devices: devicesPage(theme)
                        case .browser: BrowserSettings(roster: roster, theme: theme, model: $browser)
                        case .plugins: PluginsSettings(roster: roster, theme: theme, model: $plugins)
                        case .wallet: walletPage(theme)
                        case .appearance: appearancePage(theme)
                        case .about: aboutPage(theme)
                        }
                    }
                    .padding(.top, 12)
                    .padding(.bottom, 2)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.never)
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 22)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(width: 720)
        .frame(minHeight: 320, idealHeight: 480, maxHeight: 480)
        .background(theme.canvas, in: RoundedRectangle(cornerRadius: 16))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(theme.hairline))
        // One shadow, under the panel as a whole, not one under every card inside it.
        .compositingGroup()
        .shadow(color: .black.opacity(0.25), radius: 30, y: 10)
        // Clear of the window's edges.
        .padding(.vertical, 28)
        // Reads when Settings opens, again once the roster finishes loading, and quietly rechecks
        // while Settings stays visible so remote bot or mode changes cannot leave a stale claim.
        .task(id: "\(roster.phase)-\(roster.loadCount)-\(roster.recoveries)") {
            guard roster.phase == .loaded else { browser = nil; return }
            if browser?.isCurrentConnection != true { browser = roster.browserSettingsModel() }
            async let loadBrowser: Void = browser?.load() ?? ()
            await roster.readApprovals()
            await loadBrowser
            while !Task.isCancelled {
                try? await Task.sleep(for: roster.approvalsRecheckInterval)
                guard !Task.isCancelled else { return }
                await roster.recheckApprovals()
            }
        }
        // Cancel is what Return does, matching /approvals off in chat, with no colour tint.
        .alert("Turn off command approvals?", isPresented: $isConfirmingNeverAsk) {
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            Button("Never Ask") { Task { await roster.setApprovals(.off) } }
        } message: {
            Text("Every bot on \(roster.gatewayName ?? "this gateway") will stop asking before running commands, including ones that delete files.")
        }
        .onAppear { pairing = roster.pairing() }
        .sheet(item: $diagnosticsSnapshot) { snapshot in
            DiagnosticsSheet(snapshot: snapshot) { diagnosticsSnapshot = nil }
        }
        .onChange(of: roster.phase) {
            showsPairing = false
            pairing = roster.pairing()
        }
        .confirmationDialog(roster.isThisMac ? "Disconnect from Hermes on this Mac?" : "Disconnect from this gateway?", isPresented: $isConfirmingSignOut) {
            Button("Disconnect", role: .destructive) {
                close()
                Task { await roster.signOut() }
            }
        } message: {
            Text(roster.isThisMac ? "Your bots and their chats stay in Hermes."
                : roster.isSynced ? "Only this Mac will disconnect. The server stays in iCloud, and your bots and their chats stay on the gateway."
                : roster.isSignedIn ? "Its address and your sign-in are removed from this Mac. Your bots and their chats stay on the gateway."
                : "Its address and token are removed from this Mac. Your bots and their chats stay on the gateway.")
        }
    }

    private func sidebar(_ theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Settings")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(theme.text)
                .padding(.leading, 8)
                .padding(.bottom, 12)
            ForEach(SettingsPage.allCases) { item in
                let isChosen = page == item
                WhenHovered { isHovered in
                    Button { page = item } label: {
                        HStack(spacing: 9) {
                            // A tile of its own colour, as in System Settings: it says which page it is.
                            SettingsTile(item.tile, side: 20)
                            Text(item.title)
                                .font(.system(size: 13, weight: isChosen ? .medium : .regular))
                                .foregroundStyle(theme.text)
                            Spacer(minLength: 0)
                            if item == .browser, browser?.needsRecommendedSetup == true {
                                Circle()
                                    .fill(theme.unread)
                                    .frame(width: 6, height: 6)
                                    .accessibilityLabel("Setup recommended")
                            }
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 30)
                        .background(isChosen ? theme.chosen : theme.hover.opacity(isHovered ? 1 : 0), in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isChosen ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.top, 18)
        .frame(width: 188)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(theme.sidebar)
    }

    @ViewBuilder private func serverPage(_ theme: Theme) -> some View {
        card(theme) {
            HStack(spacing: 12) {
                GatewayBadge(isOnCard: true)
                VStack(alignment: .leading, spacing: 2) {
                    if isNaming {
                        TextField(roster.gatewayAddress ?? "Name", text: $name)
                            .textFieldStyle(.plain)
                            .font(.system(size: 14))
                            .foregroundStyle(theme.text)
                            .focused($isNamingFocused)
                            .onSubmit(finishNaming)
                            // Escape leaves the name as it was, and Settings open.
                            .onExitCommand { isNaming = false }
                            .accessibilityLabel("Gateway name")
                    } else {
                        HStack(spacing: 6) {
                            Text(roster.gatewayName ?? "Not connected")
                                .font(.system(size: 14))
                                .foregroundStyle(theme.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if roster.gatewayAddress != nil, !roster.gatewayIsFixed {
                                // A name of the person's own in place of a long address.
                                WhenHovered { isHovered in
                                    Button {
                                        name = roster.gatewayNickname ?? ""
                                        nameAtOpen = name
                                        isNaming = true
                                        isNamingFocused = true
                                    } label: {
                                        Image(systemName: "pencil")
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(isHovered ? theme.text : theme.secondaryText)
                                            .frame(width: 20, height: 20)
                                            .background(theme.hover.opacity(isHovered ? 1 : 0), in: Circle())
                                            .contentShape(Circle())
                                    }
                                }
                                .buttonStyle(.plain)
                                .help("Rename")
                                .accessibilityLabel("Rename gateway")
                            }
                        }
                    }
                    Text(status)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(2)
                }
                Spacer()
                if !roster.gatewayIsFixed {
                    pill("Disconnect", theme) { isConfirmingSignOut = true }
                }
            }
            .padding(14)
        }
        let showsApprovals = roster.approvals != .unknown && roster.approvals != .unavailable
        let showsProviders = roster.canAddProvider && roster.phase == .loaded
        if showsApprovals || showsProviders {
            section("Bots", theme)
            card(theme) {
                // Only where the gateway scopes settings per bot and knows approvals.mode.
                if showsApprovals {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Approvals")
                                .font(.system(size: 14))
                                .foregroundStyle(theme.text)
                            Text(roster.approvalsProblem ?? approvalsNote)
                                .font(.system(size: 12))
                                .foregroundStyle(theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                            if roster.approvals == .unconfirmed {
                                pill("Try Again", theme) { Task { await roster.tryApprovalsAgain() } }
                                    .padding(.top, 6)
                            }
                        }
                        Spacer(minLength: 8)
                        Menu {
                            ForEach(ApprovalMode.allCases, id: \.self) { mode in
                                Toggle(isOn: Binding(
                                    get: { roster.approvals == .every(mode) },
                                    set: { _ in
                                        guard roster.approvals != .every(mode) else { return }
                                        if mode == .off { isConfirmingNeverAsk = true } else { Task { await roster.setApprovals(mode) } }
                                    }
                                )) {
                                    Text(Self.name(of: mode))
                                    Text(Self.summary(of: mode))
                                }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Text(approvalsLabel)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(theme.secondaryText)
                            }
                            .font(.system(size: 13))
                            .foregroundStyle(theme.text)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(theme.raised, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.hairline))
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .fixedSize()
                        .accessibilityLabel("Approvals")
                        // One change at a time, as it goes to every bot in turn.
                        .disabled(roster.isSettingApprovals || roster.approvals == .checking)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
                if showsApprovals, showsProviders {
                    theme.hairline.frame(height: 1).padding(.horizontal, 14)
                }
                if showsProviders {
                    HStack {
                        Text("Model providers")
                            .font(.system(size: 14))
                            .foregroundStyle(theme.text)
                        Spacer(minLength: 12)
                        pill("Add a Provider…", theme) {
                            close()
                            roster.addProvider()
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 46)
                }
            }
        }
        if roster.phase == .loaded, pairing != .nothing {
            section("iPhone and iPad", theme)
            card(theme) {
                // A code the iPhone app scans to sign in to this Hermes server.
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Connect iPhone or iPad")
                            .font(.system(size: 14))
                            .foregroundStyle(theme.text)
                        Text(pairing == .onlyThisMac
                             ? "This address only works on this Mac."
                             : "Share this server with another device.")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.secondaryText)
                    }
                    Spacer(minLength: 12)
                    if pairing == .onlyThisMac {
                        pill("How to Connect", theme) { showsPairing = true }
                            .popover(isPresented: $showsPairing, arrowEdge: .trailing) { PrivateAccessView(roster: roster) }
                    } else if case .code(let code) = pairing {
                        pill("Show Code", theme) { showsPairing = true }
                            .popover(isPresented: $showsPairing, arrowEdge: .trailing) { PairingCodeView(code: code, roster: roster) }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(minHeight: 46)
            }
        }
    }

    @ViewBuilder private func devicesPage(_ theme: Theme) -> some View {
        section("This Mac", theme, first: true)
        card(theme) { MacAccess(link: roster.macLink, theme: theme, isRemoteGateway: !roster.isThisMac) }
    }

    @ViewBuilder private func walletPage(_ theme: Theme) -> some View {
        if roster.phase == .loaded {
            let access = roster.walletAccess()
            card(theme) {
                WalletButton(access: access, kind: .card).padding(.horizontal, 14)
                theme.hairline.frame(height: 1).padding(.horizontal, 14)
                WalletButton(access: access, kind: .address).padding(.horizontal, 14)
            }
            Text("Kept on \(roster.gatewayName ?? "your server") for your bots to use at checkout.")
                .font(.system(size: 12))
                .foregroundStyle(theme.secondaryText)
                .padding(.top, 8)
                .padding(.leading, 2)
        } else {
            Text("Connect to a server to use your wallet.")
                .font(.system(size: 13))
                .foregroundStyle(theme.secondaryText)
        }
    }

    @ViewBuilder private func appearancePage(_ theme: Theme) -> some View {
        card(theme) {
            HStack {
                Text("Theme")
                    .font(.system(size: 14))
                    .foregroundStyle(theme.text)
                Spacer()
                Menu {
                    Picker("Theme", selection: $appearance) {
                        ForEach(Appearance.allCases) { Text($0.name).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } label: {
                    HStack(spacing: 5) {
                        Text(appearance.name)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(theme.secondaryText)
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(theme.text)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(theme.raised, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.hairline))
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityLabel("Theme")
            }
            .padding(.horizontal, 14)
            .frame(height: 46)
            theme.hairline.frame(height: 1)
                .padding(.horizontal, 14)
            HStack {
                Text(SentBubble.colorLabel)
                    .font(.system(size: 14))
                    .foregroundStyle(theme.text)
                Spacer(minLength: 12)
                Toggle(SentBubble.colorLabel, isOn: $takesBotColor)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    // An on switch is a selection.
                    .tint(theme.unread)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            theme.hairline.frame(height: 1)
                .padding(.horizontal, 14)
            appIconRow(theme)
        }

    }

    @ViewBuilder private func aboutPage(_ theme: Theme) -> some View {
        card(theme) {
            if let current = updates.current {
                HStack {
                    Text("Version \(current)")
                        .font(.system(size: 14))
                        .foregroundStyle(theme.text)
                    Spacer(minLength: 12)
                    if updates.isOn {
                        pill("Check for Updates", theme, isEnabled: updates.canCheck) { updates.check() }
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 46)
                if updates.isOn {
                    theme.hairline.frame(height: 1)
                        .padding(.horizontal, 14)
                    HStack {
                        Text("Check for updates automatically")
                            .font(.system(size: 14))
                            .foregroundStyle(theme.text)
                        Spacer(minLength: 12)
                        Toggle("Check for updates automatically", isOn: Bindable(updates).checksAutomatically)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            // An on switch is a selection.
                            .tint(theme.unread)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 46)
                }
                theme.hairline.frame(height: 1)
                    .padding(.horizontal, 14)
            }
            HStack {
                Text("Hermie is free. If it's useful to you, you can buy me a coffee.")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                pill("Ko-fi", theme) {
                    if let link = URL(string: "https://ko-fi.com/dantemoony") { openURL(link) }
                }
                .help("Opens ko-fi.com/dantemoony in your browser")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        let telemetryEnabled = telemetry.isEnabled
        section("Privacy", theme)
        card(theme) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(TelemetryCopy.settingsToggleTitle)
                        .font(.system(size: 14))
                        .foregroundStyle(theme.text)
                    Text(TelemetryCopy.settingsToggleSummary)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle(TelemetryCopy.settingsToggleTitle, isOn: Binding(
                    get: { telemetryEnabled },
                    set: { telemetry.setEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(theme.unread)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            theme.hairline.frame(height: 1)
                .padding(.horizontal, 14)
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Diagnostics")
                        .font(.system(size: 14))
                        .foregroundStyle(theme.text)
                    Text(TelemetryCopy.shareDiagnosticsSummary)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                pill(TelemetryCopy.shareDiagnosticsTitle, theme) {
                    diagnosticsSnapshot = telemetry.makeDiagnosticsSnapshot()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            theme.hairline.frame(height: 1)
                .padding(.horizontal, 14)
            HStack {
                Text(TelemetryCopy.privacyPolicyLabel)
                    .font(.system(size: 14))
                    .foregroundStyle(theme.text)
                Spacer(minLength: 12)
                pill("Open", theme) { openURL(Telemetry.privacyPolicyURL) }
                    .help("Opens hermiebot.com/privacy in your browser")
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
        }
    }

    private var status: String {
        if roster.gatewayIsFixed { return "Set by HERMES_URL for this run" }
        switch roster.phase {
        case .loaded:
            if roster.signInNotSaved { return "Your sign-in couldn't be saved to the Keychain. You'll be asked to sign in again next time." }
            let bots = roster.bots.count == 1 ? "1 bot" : "\(roster.bots.count) bots"
            // With a name of its own showing, the address is still to be found here.
            if roster.gatewayNickname != nil, let address = roster.gatewayAddress { return "\(address) · \(bots)" }
            return bots
        case .loading: return "Connecting…"
        case .failed(let problem): return problem
        case .needsSetup: return ""
        }
    }

    /// Hermes's own modes, in words.
    static func name(of mode: ApprovalMode) -> String {
        switch mode {
        case .manual: "Ask every time"
        case .smart: "Ask for risky things"
        case .off: "Never ask"
        }
    }

    /// Brief explanation shown under each choice in the Approvals menu.
    static func summary(of mode: ApprovalMode) -> String {
        switch mode {
        case .manual: "Pause before any command Hermes counts as risky."
        case .smart: "Let safe checks run; ask when a command still seems risky."
        case .off: "Run commands without stopping to ask."
        }
    }

    private var approvalsLabel: String {
        if roster.isSettingApprovals { return "Saving…" }
        switch roster.approvals {
        case .every(let mode): return Self.name(of: mode)
        case .mixed: return "Mixed"
        case .checking: return "Checking…"
        default: return "Not confirmed"
        }
    }

    private var approvalsNote: String {
        let gateway = roster.gatewayName ?? "this gateway"
        if roster.isSettingApprovals { return "Saving for every bot on \(gateway)…" }
        switch roster.approvals {
        case .every(.manual): return "Bots stop and ask before any command Hermes counts as risky. For every bot."
        case .every(.smart): return "Hermes takes a second look and asks only when a command still seems risky. For every bot."
        case .every(.off): return "Bots run commands without stopping to ask. For every bot."
        case .checking: return "Checking how bots on \(gateway) ask before acting."
        case .unconfirmed: return "Couldn't confirm how bots on \(gateway) ask before acting."
        default: return "Your bots don't all ask the same way. Picking one sets it for every bot on \(gateway)."
        }
    }

    private func finishNaming() {
        // Only what the person typed: another device may have named it since this was opened.
        if name != nameAtOpen { roster.nameGateway(name) }
        isNaming = false
    }

    /// The icon in the Dock: the system's, or one of the three whatever the system's style.
    /// macOS reads an app's icon from its signed bundle, so the choice shows only while the
    /// app is open (`DockIcon`), and the caption says so.
    private func appIconRow(_ theme: Theme) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(AppIconChoice.label)
                    .font(.system(size: 14))
                    .foregroundStyle(theme.text)
                Text("Changes the Dock icon while open.")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                ForEach(AppIconChoice.allCases) { choice in
                    let isChosen = appIcon == choice
                    WhenHovered { isHovered in
                        Button { appIcon = choice } label: {
                            VStack(spacing: 4) {
                                AppIconChoiceArt(choice, side: 36, cornerRadius: 8)
                                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(theme.hairline, lineWidth: 1))
                                    .padding(3)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(
                                            isChosen ? theme.unread : isHovered ? theme.secondaryText.opacity(0.35) : .clear,
                                            lineWidth: 2))
                                Text(choice.name)
                                    .font(.system(size: 11, weight: isChosen ? .medium : .regular))
                                    .foregroundStyle(isChosen ? theme.text : theme.secondaryText)
                                    .frame(minWidth: 42)
                            }
                            .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(choice.spokenName)
                    .accessibilityAddTraits(isChosen ? .isSelected : [])
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(AppIconChoice.label)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func section(_ title: String, _ theme: Theme, first: Bool = false) -> some View {
        Text(title)
            .font(.system(size: 12))
            .foregroundStyle(theme.secondaryText)
            .padding(.top, first ? 0 : 22)
            .padding(.bottom, 8)
            .padding(.leading, 2)
    }

    private func card(_ theme: Theme, @ViewBuilder content: () -> some View) -> some View {
        // One stack, so a card of several rows has one background and one edge, not one each.
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.bubbleEdge))
    }

    private func pill(_ title: String, _ theme: Theme, isEnabled: Bool = true, action: @escaping () -> Void) -> some View {
        WhenHovered { isHovered in
            Button(action: action) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(isEnabled ? theme.text : theme.secondaryText)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    // A control that is disabled does not answer the pointer.
                    .background(isHovered && isEnabled ? theme.raisedHover : theme.raised, in: Capsule())
                    .overlay(Capsule().strokeBorder(theme.hairline))
            }
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .fixedSize()
    }
}

/// The pages of Settings, in the order the sidebar lists them.
enum SettingsPage: String, CaseIterable, Identifiable {
    case server, devices, browser, plugins, wallet, appearance, about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .server: "Server"
        case .devices: "Devices"
        case .browser: "Browser"
        case .plugins: "Plugins"
        case .wallet: "Wallet"
        case .appearance: "Appearance"
        case .about: "About"
        }
    }

    var tile: SettingsTile.Kind {
        switch self {
        case .server: .server
        case .devices: .devices
        case .browser: .browser
        case .plugins: .plugins
        case .wallet: .wallet
        case .appearance: .appearance
        case .about: .about
        }
    }
}
