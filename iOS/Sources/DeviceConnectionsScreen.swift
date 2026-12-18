import HermesBotCore
import HermesBotUI
import SwiftUI
import ContactsUI

private typealias Source = DeviceConnections.Source

private extension Source {
    var name: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .calendar: "calendar"
        case .reminders: "checklist"
        case .contacts: "person.crop.circle"
        }
    }
    var detail: String {
        switch self {
        case .calendar: "Find time for a run"
        case .reminders: "Add to your grocery list"
        case .contacts: "Look up an email address"
        }
    }
}

extension DeviceConnections {
    var disclosure: String {
        if phone?.sample == true { return "Sample data only. Nothing on this device is read or changed." }
        if isSample { return "Sample data only. Your bots use a test server." }
        guard let destination else { return "Hermie keeps these results off your Hermes server." }
        return "Connected sources on this \(Device.name) can share relevant results with \(destination) and save calendar, reminder, or Health updates when you ask. Answers may stay in chat history and be reused."
    }
}

struct SystemAccess: View {
    @Environment(\.openURL) private var openURL
    var body: some View {
        Button("Open Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
        .foregroundStyle(.blue).frame(minHeight: 44)
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Simulate the first OS decision without touching TCC, Settings or a real store.
private struct SamplePermission: ViewModifier {
    let source: Source
    @Binding var presented: Bool
    let answer: (Bool) -> Void

    func body(content: Content) -> some View {
        content.alert("Allow sample \(source.name)?", isPresented: $presented) {
            Button("Don’t Allow", role: .cancel) { answer(false) }
            Button("Allow") { answer(true) }
        } message: {
            Text("Hermie will use fictional data. Nothing on this \(Device.name) will be read or changed.")
        }
    }
}

#endif

struct DeviceInvitation: View {
    let connections: DeviceConnections
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        let started = connections.connectedCount > 0
        ScrollView {
            VStack(spacing: 0) {
                BotAvatar(.main, size: 72, isWorking: false).padding(.top, 32)
                Text("Connect this \(Device.name)")
                    .font(.system(size: 24, weight: .bold, design: .rounded)).padding(.top, 20)
                Text("Choose what Hermie can use when you ask. Change this anytime in Settings.")
                    .font(.body).foregroundStyle(theme.secondaryText)
                    .multilineTextAlignment(.center).padding(.top, 8).padding(.horizontal, 12)
                VStack(spacing: 0) {
                    ForEach(connections.rows, id: \.self) { source in
                        if source != connections.rows.first { Divider().padding(.leading, 36) }
                        SourceRow(source: source, connections: connections, invitation: true)
                    }
                }
                .padding(.horizontal, 16)
                .background(theme.bubble, in: RoundedRectangle(cornerRadius: 20))
                .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(theme.bubbleEdge))
                .padding(.vertical, 24)
                if started {
                    Button("Continue") { connections.finishedSetup = true }.buttonStyle(PrimaryButtonStyle())
                } else {
                    Button("Not now") { connections.finishedSetup = true }
                        .frame(minHeight: 50).fontWeight(.medium)
                }
                Text(connections.disclosure)
                    .font(.footnote).multilineTextAlignment(.center)
                    .foregroundStyle(theme.secondaryText).padding(.top, 12)
            }
            .foregroundStyle(theme.text)
            .frame(maxWidth: 400).padding(.horizontal, 20).frame(maxWidth: .infinity)
        }
        .background(theme.canvas.ignoresSafeArea())
    }
}

private enum PhoneSource: String, CaseIterable {
    case health, location, calendar, reminders, contacts, alarms

    var original: Source? { Source(rawValue: rawValue) }
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .health: "heart"
        case .location: "location"
        case .alarms: "alarm"
        default: original?.symbol ?? ""
        }
    }
    var detail: String {
        switch self {
        case .health: "Sleep, workouts, nutrition"
        case .location: "Places and travel times"
        case .alarms: "Wake-ups and timers"
        default: original?.detail ?? ""
        }
    }

    @MainActor func access(_ connections: DeviceConnections) -> DeviceConnections.Access {
        if let original { return connections.access(original) }
        guard let phone = connections.phone else { return .unavailable }
        switch self {
        case .health: return phone.health.enabled ? .connected : .available
        case .location:
            return phone.outings.locationDenied ? .denied : phone.outings.locationEnabled ? .connected : .available
        case .alarms:
            return phone.outings.alarmsDenied ? .denied : phone.outings.alarmsEnabled ? .connected : .available
        default: return .unavailable
        }
    }
}

private extension DeviceConnections {
    var rows: [PhoneSource] { phone == nil ? [.calendar, .reminders, .contacts] : PhoneSource.allCases }
    var connectedCount: Int { rows.filter { $0.access(self) == .connected }.count }
}

private struct SourceRow: View {
    let source: PhoneSource
    let connections: DeviceConnections
    var invitation = false
    @Environment(\.colorScheme) private var scheme
    @State private var asking = false
    @State private var pickingContacts = false
    @State private var changing = false
    private var theme: Theme { Theme(scheme) }
    private var state: DeviceConnections.Access { source.access(connections) }
    private var limited: Bool {
        source == .contacts && state == .connected && connections.limited(.contacts)
    }

    private var detail: String {
        if limited { return "Selected contacts" }
        if state == .denied { return connections.isSample ? "Sample access denied" : "Access off" }
        if state == .unavailable { return "Restricted" }
        return source.detail
    }

    private func change(_ enabled: Bool) {
        guard !changing else { return }
        #if DEBUG && targetEnvironment(simulator)
        if connections.isSample, source.original != nil, enabled { asking = true; return }
        #endif
        changing = true
        Task {
            defer { changing = false }
            if let original = source.original {
                if enabled { await connections.connect(original) }
                else { connections.disconnect(original) }
                connections.phone?.outings.refresh()
            } else if let phone = connections.phone {
                switch source {
                case .health:
                    if enabled { await phone.health.connect() }
                    else { phone.health.disconnect() }
                case .alarms: await phone.outings.setAlarms(enabled)
                case .location: await phone.outings.setLocation(enabled)
                default: break
                }
            }
        }
    }

    @ViewBuilder private var label: some View {
        HStack(spacing: 12) {
            Image(systemName: source.symbol).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(source.title).font(invitation ? .headline : .body)
                Text(detail).font(.subheadline).foregroundStyle(theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            label
            Spacer(minLength: 0)
            if state == .denied && !connections.isSample { SystemAccess() }
            else if state == .unavailable { EmptyView() }
            else if !invitation {
                Toggle(source.title, isOn: Binding(get: { state == .connected }, set: change))
                    .labelsHidden().tint(.green)
            } else if state == .connected {
                Button { change(false) } label: {
                    Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(theme.unread)
                        .frame(width: 88, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("\(source.title) connected").accessibilityHint("Disconnect")
            } else {
                Button { change(true) } label: {
                    Text("Connect").font(.subheadline.weight(.medium)).padding(.horizontal, 14).padding(.vertical, 8)
                        .background(theme.raised, in: Capsule())
                        .overlay(Capsule().strokeBorder(theme.hairline))
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Connect \(source.title)")
            }
        }
        .padding(.vertical, invitation ? 8 : 3)
        .disabled(changing || connections.requesting != nil || connections.phone?.health.connecting == true)
        #if DEBUG && targetEnvironment(simulator)
        .modifier(SamplePermission(source: source.original ?? .calendar, presented: $asking) {
            if let original = source.original { connections.simulate(original, allow: $0) }
        })
        #endif
        if !invitation && limited {
            Button("Choose More Contacts…") { pickingContacts = true }
                .tint(.blue)
                .contactAccessPicker(isPresented: $pickingContacts) { _ in connections.refreshPermissions() }
        }
        if source == .health, let message = connections.phone?.health.message {
            Text(message).font(.footnote).foregroundStyle(theme.secondaryText)
        }
    }
}

struct DeviceSettings: View {
    let connections: DeviceConnections
    var body: some View {
        Section {
            if let phone = connections.phone {
                NavigationLink {
                    PhoneSettings(connections: connections, phone: phone)
                } label: {
                    LabeledContent("This \(Device.name)", value: connections.connectedCount == 0 ? "Off" : "\(connections.connectedCount) connected")
                }
                NavigationLink {
                    YourMac(link: phone.mac, sample: phone.sample)
                } label: {
                    LabeledContent("Your Mac", value: phone.mac.onlineMacs.first?.name ?? "Offline")
                }
            } else {
                ForEach(connections.rows, id: \.self) { SourceRow(source: $0, connections: connections) }
                #if DEBUG && targetEnvironment(simulator)
                if connections.isSample { Button("Reset sample connections") { connections.resetSample() }.tint(.blue) }
                #endif
            }
        } footer: {
            if connections.phone == nil { Text(connections.disclosure) }
        }
    }
}

struct PhoneSettings: View {
    let connections: DeviceConnections
    let phone: PhoneFeatures
    var body: some View {
        Form {
            Section {
                ForEach(connections.rows, id: \.self) { SourceRow(source: $0, connections: connections) }
            } header: {
                Text("Use in any bot chat on this device.")
                    .textCase(nil)
            } footer: {
                Text(connections.disclosure)
            }
            Section {
                NavigationLink("Manage Health") { WellnessSettings(center: phone.health) }
            } footer: {
                Text("Choose what to share in Apple Health. Hermie uses the data available on this \(Device.name).")
            }
        }
        .navigationTitle("This \(Device.name)")
    }
}

#if DEBUG && targetEnvironment(simulator)
struct DeviceQuestion: View {
    let turn: DeviceTurn
    let bot: String
    let theme: Theme
    @State private var asking = false

    var body: some View {
        Card(theme) {
            CardHeader(symbol: turn.source.symbol, title: "Connect \(turn.source.name)",
                       waits: nil, since: .now, theme: theme)
            Text(reason + " Once connected, all your bots can use it when you ask.")
                .font(.system(size: 15)).foregroundStyle(theme.text)
            Text("Sample data only · Test server").font(.footnote).foregroundStyle(theme.secondaryText)
            HStack {
                CardButton("Not now", theme: theme) { turn.cancel() }
                CardButton("Connect", isPrimary: true, theme: theme) { asking = true }
            }
        }
        .bubbleWidth()
        .modifier(SamplePermission(source: turn.source, presented: $asking) { turn.decide(allow: $0) })
    }

    private var reason: String {
        switch turn.source {
        case .calendar: "\(bot) can check when you’re free on this \(Device.name)."
        case .reminders: "\(bot) can add this to your grocery list."
        case .contacts: "\(bot) can look up Sam’s email address."
        }
    }
}

struct DeviceReceipt: View {
    let connections: DeviceConnections
    let session: String
    let row: Int
    let theme: Theme

    var body: some View {
        if let item = connections.reminder(in: session, row: row) {
            ReplyReceipt(theme, symbol: "checklist",
                         status: item.removed ? "Removed from Groceries · Sample" : "Added to Groceries · Sample",
                         title: item.title, removed: item.removed,
                         undo: connections.access(.reminders) == .connected ? { connections.undo(item, in: session, row: row) } : nil)
            .bubbleWidth()
        }
    }
}
#endif

struct DeviceAnswer: View {
    let operation: DeviceOperation
    let color: AvatarColor
    @Environment(\.colorScheme) private var scheme
    private var theme: Theme { Theme(scheme) }
    private var source: Source { operation.source }
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !operation.submitted {
                Text(verbatim: operation.words)
                    .font(.system(size: 17)).foregroundStyle(color.words(scheme))
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(color.fill(scheme), in: RoundedRectangle(cornerRadius: 20))
                    .bubbleWidth(.trailing).padding(.leading, 56)
            }
            if !operation.submitted || operation.state != .running { answer.bubbleWidth() }
        }
    }

    @ViewBuilder private var answer: some View {
        switch operation.state {
        case .ask:
            Card(theme) {
                CardHeader(symbol: source.symbol, title: "Connect \(source.name)", waits: nil, since: .now, theme: theme)
                Text("Use \(source.name) when you ask in any bot chat on this \(Device.name).")
                    .font(.subheadline)
                Text(operation.sources.disclosure).font(.footnote).foregroundStyle(theme.secondaryText)
                HStack {
                    CardButton("Not now", theme: theme) { operation.cancel() }
                    CardButton("Connect", isPrimary: true, theme: theme) { Task { await operation.allow() } }
                }.disabled(operation.busy)
            }
        case .running:
            ProgressView().padding(10)
        case .closed:
            Text("\(source.name) not connected · [This \(Device.name)](hermie://device)").foregroundStyle(theme.secondaryText).font(.footnote)
        case .denied, .off:
            Card(theme) {
                CardHeader(symbol: source.symbol, title: source.name, waits: nil, since: .now, theme: theme)
                if operation.state == .off {
                    Text("Turn on \(source.name) in [This \(Device.name)](hermie://device).")
                } else if operation.sources.access(source) == .unavailable {
                    Text("\(source.name) access is restricted on this \(Device.name).")
                } else {
                    Text("\(source.name) access is off for Hermie.")
                    CardButton("Open Settings", isPrimary: true, theme: theme) {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
            }.font(.subheadline)
        case .result(.added), .removed, .undoFailed:
            receipt
        case .result(let outcome):
            Card(theme) {
                Label("\(source.name) · On this \(Device.name)", systemImage: source.symbol)
                    .font(.footnote).foregroundStyle(theme.secondaryText)
                Text(verbatim: message(outcome)).textSelection(.enabled)
            }
        }
    }

    private func message(_ outcome: DeviceOutcome) -> String {
        switch outcome {
        case .answer(let answer): answer
        case .missing: source == .contacts ? "I couldn’t find that detail in the contacts I can see." : "I couldn’t find that list. Try its exact name."
        case .ambiguous: source == .contacts ? "I found more than one match. Try a full name or check Contacts." : "More than one list has that name. Try a different list."
        case .uncertain: "Check Reminders before adding this again. I couldn’t confirm the change."
        case .unchanged: "I couldn’t add this reminder. Check that you can edit the list."
        default: "I couldn’t check \(source.name). Try again later."
        }
    }

    @ViewBuilder private var receipt: some View {
        if case .addReminder(let title, _) = operation.action {
            let removed = operation.state == .removed
            if case .result(.added(let list, _)) = operation.state {
                ReplyReceipt(theme, symbol: "checklist", status: "Added to \(list)", title: title,
                             undo: operation.sources.access(.reminders) == .connected ? { Task { await operation.undo() } } : nil)
                    .disabled(operation.busy)
            } else {
                ReplyReceipt(theme, symbol: "checklist",
                             status: removed ? "Reminder removed" : "Couldn’t undo. Check Reminders.",
                             title: title, removed: removed)
            }
        }
    }
}
