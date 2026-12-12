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
    @State private var isConfirmingSignOut = false
    @State private var isConfirmingNeverAsk = false
    @Environment(PushModel.self) private var push
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let theme = Theme(scheme)
        NavigationStack {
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
                    // A row of the gateway's, as the Mac's.
                    if roster.canAddProvider, roster.phase == .loaded {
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
                    Text("Gateway")
                } footer: {
                    Text(status)
                }

                // Only where the gateway scopes settings per bot and knows approvals.mode.
                if roster.approvals != .unknown, roster.approvals != .unavailable {
                    Section {
                        approvals(theme)
                        if roster.approvals == .unconfirmed {
                            Button("Try Again") { Task { await roster.tryApprovalsAgain() } }
                        }
                    } header: {
                        Text("Permissions")
                    } footer: {
                        Text(roster.approvalsProblem ?? approvalsNote)
                    }
                }

                NotificationsSection(roster: roster)

                Section("Appearance") {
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

                if !roster.gatewayIsFixed {
                    Section {
                        Button("Disconnect", role: .destructive) { isConfirmingSignOut = true }
                    }
                }

                Section {
                    Link("Support Hermie on Ko-fi", destination: URL(string: "https://ko-fi.com/dantemoony")!)
                } footer: {
                    if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                        Text("Hermie \(version)")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(theme.canvas)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        save()
                        dismiss()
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
        }
        .onAppear {
            name = roster.gatewayNickname ?? ""
            nameAtOpen = name
            push.isInSettings = true
        }
        // Read when Settings opens, again once the roster finishes loading, and quietly
        // checked again while it stays open, so bots or modes changed elsewhere cannot leave
        // a stale claim.
        .task(id: roster.phase) {
            guard roster.phase == .loaded else { return }
            await roster.readApprovals()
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
        case .every(.manual): return "Bots stop and ask before any command Hermes counts as risky. For every bot on \(gateway)."
        case .every(.smart): return "Hermes takes a second look and asks only when a command still seems risky. For every bot on \(gateway)."
        case .every(.off): return "Bots run commands without stopping to ask. For every bot on \(gateway)."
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

/// What this device is called in a sentence.
enum Device {
    @MainActor static var name: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
}
