import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Light, dark, or whatever the phone is set to.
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

/// Settings, as a sheet from the gateway's badge: the gateway and its name, how the app
/// looks, and the way out.
struct SettingsScreen: View {
    let roster: RosterModel
    @AppStorage(Appearance.key) private var appearance = Appearance.system
    @AppStorage(SentBubble.colorKey) private var takesBotColor = true
    @State private var name = ""
    /// The name when Settings opened: only a change the person typed is saved.
    @State private var nameAtOpen = ""
    @State private var tryingHermie = false
    @State private var isConfirmingSignOut = false
    /// Kept while Settings is open, so a restart owed is still shown after going back.
    @State private var plugins: PluginsModel?
    @State private var browser: BrowserSettingsModel?
    @State private var isConfirmingNeverAsk = false
    @State private var diagnosticsSnapshot: DiagnosticsSnapshot?
    private let telemetry = TelemetryModel.shared
    @Environment(PushModel.self) private var push
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let theme = Theme(scheme)
        NavigationStack {
            Form {
                Section {
                    NavigationLink { serverPage(theme) } label: {
                        HStack(spacing: 12) {
                            SettingsTile(.server, side: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(roster.gatewayName ?? "Not connected")
                                    .font(.headline)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(status)
                                    .font(.subheadline)
                                    .foregroundStyle(theme.secondaryText)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                Section {
                    if push.isOffered {
                        NavigationLink { Form { NotificationsSection(roster: roster) }.settingsPage(theme).navigationTitle("Notifications").navigationBarTitleDisplayMode(.inline) } label: {
                            row(.notifications, "Notifications", value: push.isOn ? "On" : "Off")
                        }
                    }
                    if let connections = roster.deviceConnections {
                        NavigationLink { Form { DeviceSettings(connections: connections) }.settingsPage(theme).navigationTitle("Devices").navigationBarTitleDisplayMode(.inline) } label: {
                            row(.devices, "Devices", value: connections.phone?.mac.hasOnlineMac == true ? "Mac connected" : nil)
                        }
                    }
                    if roster.phase == .loaded {
                        NavigationLink { PhoneBrowserSettings(roster: roster, model: $browser) } label: {
                            let summary: String? = {
                                if browser?.macBrowserRoutingEnabled == true { return browser?.settingsSummary }
                                if roster.deviceConnections?.phoneBrowserEnabled == true,
                                   roster.deviceConnections?.gatewaySupportsPhoneBrowser == true {
                                    return "This \(Device.name)"
                                }
                                return browser?.settingsSummary
                            }()
                            row(.browser, "Browser", value: summary)
                        }
                        NavigationLink { PhonePluginsSettings(roster: roster, model: $plugins) } label: { row(.plugins, "Plugins") }
                        NavigationLink { walletPage(theme) } label: { row(.wallet, "Wallet") }
                    }
                }
                Section {
                    NavigationLink { appearancePage(theme) } label: {
                        row(.appearance, "Appearance", value: appearance == .system ? "System" : appearance.name)
                    }
                    NavigationLink { aboutPage } label: { row(.about, "About") }
                }
            }
            .settingsPage(theme)
            .navigationTitle("Settings")
            .task { await roster.macLink.refreshStatus() }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        save()
                        dismiss()
                    }
                }
            }
        }
        // Cancel is the bold one, as for /approvals off in a chat.
        .alert("Turn off command approvals?", isPresented: $isConfirmingNeverAsk) {
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            Button("Never Ask") { Task { await roster.setApprovals(.off) } }
        } message: {
            Text("Every bot on \(roster.gatewayName ?? "this gateway") will stop asking before running commands, including ones that delete files.")
        }
        .sheet(isPresented: $tryingHermie) { TryHermie(fromSetup: false) }
        .sheet(item: $diagnosticsSnapshot) { snapshot in DiagnosticsSheet(snapshot: snapshot) }
        .asksToInstallNotifications(on: roster, push: push)
        .confirmationDialog("Disconnect from this gateway?", isPresented: $isConfirmingSignOut, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) {
                dismiss()
                Task { await roster.signOut() }
            }
        } message: {
            Text(roster.isSynced
                ? "Only this \(Device.name) will disconnect. The server stays in iCloud, and your bots and their chats stay on the gateway."
                : roster.isSignedIn
                ? "Its address and your sign-in are removed from this \(Device.name). Your bots and their chats stay on the gateway."
                : "Its address and token are removed from this \(Device.name). Your bots and their chats stay on the gateway.")
        }
        .onAppear {
            name = roster.gatewayNickname ?? ""
            nameAtOpen = name
            push.isInSettings = true
        }
        // Read when Settings opens, again once the roster finishes loading, and quietly
        // checked again while it stays open, so bots or modes changed elsewhere cannot leave
        // a stale claim.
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
        .onDisappear {
            save()
            push.asksToInstall = false
            push.isInSettings = false
        }
    }

    private func row(_ tile: SettingsTile.Kind, _ title: String, value: String? = nil) -> some View {
        HStack(spacing: 12) {
            SettingsTile(tile)
            Text(title)
            Spacer(minLength: 8)
            if let value { Text(value).foregroundStyle(.secondary) }
        }
    }

    private func serverPage(_ theme: Theme) -> some View {
        Form {
            Section {
                if roster.gatewayIsFixed {
                    Text(roster.gatewayName ?? "")
                } else {
                    // A long address is nothing to look at: the gateway takes a name of
                    // the person's own, shown on every device.
                    TextField("Name", text: $name)
                        .submitLabel(.done)
                        .onSubmit { roster.nameGateway(name) }
                }
                if roster.phase != .loading && roster.phase != .needsSetup {
                    ConnectionTestRow(roster: roster)
                        .id(roster.loadCount)
                }
            } footer: {
                Text(status)
            }

            let showsApprovals = roster.approvals != .unknown && roster.approvals != .unavailable
            let showsProviders = roster.canAddProvider && roster.phase == .loaded
            if showsApprovals || showsProviders {
                Section {
                    // Only where the gateway scopes settings per bot and knows approvals.mode.
                    if showsApprovals {
                        approvals(theme)
                        if roster.approvals == .unconfirmed {
                            Button("Try Again") { Task { await roster.tryApprovalsAgain() } }
                        }
                    }
                    if showsProviders {
                        Button {
                            dismiss()
                            roster.addProvider()
                        } label: {
                            HStack {
                                Text("Model providers").foregroundStyle(theme.text)
                                Spacer()
                                Text("Add a Provider…").foregroundStyle(theme.secondaryText)
                            }
                        }
                    }
                } header: {
                    Text("Bots")
                } footer: {
                    if showsApprovals { Text(roster.approvalsProblem ?? approvalsNote) }
                }
            }

            if !roster.gatewayIsFixed {
                Section {
                    Button("Disconnect", role: .destructive) { isConfirmingSignOut = true }
                }
            }
        }
        .settingsPage(Theme(scheme))
        .navigationTitle("Server")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear(perform: save)
    }

    private func walletPage(_ theme: Theme) -> some View {
        Form {
            let access = roster.walletAccess()
            Section {
                WalletButton(access: access, kind: .card)
                WalletButton(access: access, kind: .address)
            } footer: {
                Text("Kept on \(roster.gatewayName ?? "your server") for your bots to use at checkout.")
            }
        }
        .settingsPage(Theme(scheme))
        .navigationTitle("Wallet")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func appearancePage(_ theme: Theme) -> some View {
        Form {
            Section {
                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases) { Text($0.name).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Section {
                Toggle(SentBubble.colorLabel, isOn: $takesBotColor)
                    // An on switch is a selection.
                    .tint(theme.unread)
                AppIconRow()
            }
        }
        .settingsPage(Theme(scheme))
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var aboutPage: some View {
        let theme = Theme(scheme)
        let telemetryEnabled = telemetry.isEnabled
        return Form {
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                Section { LabeledContent("Version", value: version) }
            }
            Section {
                Toggle(TelemetryCopy.settingsToggleTitle, isOn: Binding(
                    get: { telemetryEnabled },
                    set: { telemetry.setEnabled($0) }
                ))
                .tint(theme.unread)
                Button(TelemetryCopy.shareDiagnosticsTitle) {
                    diagnosticsSnapshot = telemetry.makeDiagnosticsSnapshot()
                }
                Link(TelemetryCopy.privacyPolicyLabel, destination: Telemetry.privacyPolicyURL)
            } header: {
                Text("Privacy")
            } footer: {
                Text(TelemetryCopy.settingsToggleSummary)
            }
            Section {
                Button("Try Hermie") { tryingHermie = true }
                    .accessibilityHint("Explore a sample trip without leaving your account.")
                Link("Support Hermie on Ko-fi", destination: URL(string: "https://ko-fi.com/dantemoony")!)
            }
        }
        .settingsPage(theme)
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Approvals: one mode for every bot on the gateway, chosen from a menu.
    private func approvals(_ theme: Theme) -> some View {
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
            HStack {
                Text("Approvals")
                    .foregroundStyle(theme.text)
                Spacer(minLength: 8)
                Text(approvalsLabel)
                    .foregroundStyle(theme.secondaryText)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.secondaryText)
            }
        }
        .accessibilityLabel("Approvals")
        .accessibilityValue(approvalsLabel)
        // One change at a time, as it goes to every bot in turn.
        .disabled(roster.isSettingApprovals || roster.approvals == .checking)
    }

    /// Hermes's own modes, in words.
    static func name(of mode: ApprovalMode) -> String {
        switch mode {
        case .manual: "Ask every time"
        case .smart: "Ask for risky things"
        case .off: "Never ask"
        }
    }

    /// What each choice in the menu does, under its name.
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

    /// A name half typed is saved when the sheet goes.
    private func save() {
        guard !roster.gatewayIsFixed, name != nameAtOpen else { return }
        roster.nameGateway(name)
        nameAtOpen = name
    }

    private var status: String {
        if roster.gatewayIsFixed { return "Set by HERMES_URL for this run" }
        switch roster.phase {
        case .loaded:
            if roster.signInNotSaved { return "Your sign-in couldn't be saved to the Keychain. You'll be asked to sign in again next time." }
            let bots = roster.bots.count == 1 ? "1 bot" : "\(roster.bots.count) bots"
            if let address = roster.gatewayAddress { return "\(address) · \(bots)" }
            return bots
        case .loading: return "Connecting…"
        case .failed(let problem): return problem
        case .needsSetup: return ""
        }
    }
}

extension View {
    /// A page of Settings on the app's own background, as the rest of the app.
    func settingsPage(_ theme: Theme) -> some View {
        scrollContentBackground(.hidden).background(theme.canvas)
    }
}

/// What this device is called in a sentence.
enum Device {
    @MainActor static var name: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
}
