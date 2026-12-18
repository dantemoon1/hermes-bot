import AppKit
import HermesBotCore
import HermesBotUI
import Network
import SwiftUI

struct MacHelper: ViewModifier {
    let roster: RosterModel
    @State private var awake = true

    static func handle(
        _ query: MacLookup,
        fullAccess: Bool = true,
        remoteAccess: Bool = true,
        permissions: MacPermissions = .shared,
        current: @MainActor () -> Bool
    ) async -> MacReply {
        guard current(), !Task.isCancelled else { return .unshared }
        if query.isStatus {
            return .toolOutput(permissions.statusJSON(fullAccess: fullAccess, remoteAccess: remoteAccess))
        }
        if query.requiresFullAccess && !fullAccess {
            return .unshared
        }
        guard query.call != nil else { return .unshared }
        do {
            if query.command != nil {
                let output = try await MacShell.run(query, current: current)
                return current() ? .toolOutput(output) : .unshared
            }
            let output: String
            switch query.source {
            case .note: output = try await MacLibrary.notes(query)
            case .folder: output = try await MacLibrary.files(query)
            case .messages: output = try await MacMessages.query(query)
            case .calendar:
                try await MacDirectory.authorize(.calendar)
                guard current(), !Task.isCancelled else { return .unshared }
                output = try await MacDirectory.calendar(query, allowWrites: fullAccess)
            case .reminders:
                try await MacDirectory.authorize(.reminders)
                guard current(), !Task.isCancelled else { return .unshared }
                output = try await MacDirectory.reminders(query, allowWrites: fullAccess)
            case .contacts:
                try await MacDirectory.authorize(.contacts)
                guard current(), !Task.isCancelled else { return .unshared }
                output = try await MacDirectory.contacts(query)
            }
            guard current(), !Task.isCancelled else { return .unshared }
            return .toolOutput(output)
        } catch is MacMessages.TimedOut {
            guard current(), !Task.isCancelled else { return .unreadable }
            return .toolOutput("Messages search timed out. Try narrowing with a filter or date range.")
        } catch {
            guard current(), !Task.isCancelled, query.command == nil else { return .unreadable }
            let help = switch query.source {
            case .messages: "Allow Hermie in System Settings → Privacy & Security → Full Disk Access, then reopen Hermie."
            case .note: "Allow Hermie to automate Notes in System Settings → Privacy & Security → Automation."
            case .folder: "Couldn’t access those files on your Mac. Check Full Disk Access or Files & Folders in System Settings."
            case .calendar, .contacts, .reminders: "Allow Hermie in System Settings → Privacy & Security → \(query.source.name) on your Mac."
            }
            return .toolOutput(help)
        }
    }

    func body(content: Content) -> some View {
        content
            // Keep remote access alive while the Mac is awake (including locked screen).
            // Only pause on actual system sleep and resume cleanly on wake.
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
                awake = false
                roster.macLink.pause()
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                awake = true
                roster.checkConnection()
            }
            .task {
                // Probe the gateway socket whenever the Mac's network route changes (Wi-Fi switch,
                // Tailscale reconnect, dock ethernet), even when the app is serving in the background.
                let paths = AsyncStream<NWPath> { continuation in
                    let monitor = NWPathMonitor()
                    monitor.pathUpdateHandler = { continuation.yield($0) }
                    continuation.onTermination = { _ in monitor.cancel() }
                    monitor.start(queue: DispatchQueue(label: "hermie.mac.network"))
                }
                var previous: NWPath?
                var lastCheck: ContinuousClock.Instant?
                for await path in paths {
                    guard !Task.isCancelled else { return }
                    defer { previous = path }
                    guard let previous, previous != path, path.status == .satisfied else { continue }
                    let now = ContinuousClock.now
                    if let lastCheck, now - lastCheck < .seconds(2) { continue }
                    lastCheck = now
                    roster.checkConnection()
                }
            }
            .task(id: roster.phase == .loaded ? "\(roster.loadCount):\(roster.connectionGeneration)" : nil) {
                guard roster.phase == .loaded else { return }
                let link = roster.macLink
                await link.prepare(roster)
                let handler: MacLink.Handler = { [weak link] query in
                    guard let link else { return .unshared }
                    let revision = link.revision
                    let commands = link.commandRevision
                    return await Self.handle(
                        query,
                        fullAccess: link.fullAccess,
                        remoteAccess: link.remoteAccess
                    ) {
                        guard link.revision == revision, awake else { return false }
                        if !query.requiresFullAccess { return true }
                        return link.fullAccess && link.commandRevision == commands
                    }
                }
                link.local = handler
                let macName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
                await link.listen(name: macName, unlocked: { awake }, read: handler)
            }
    }
}

struct MacAccess: View {
    let link: MacLink
    let theme: Theme
    var permissions: MacPermissions = .shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row("Allow from other devices",
                link.available || !link.hasScope
                    ? "Let bots on your iPhone and iPad reach this Mac."
                    : "Update the device plugin on your server to reach this Mac remotely.") {
                Toggle("Allow from other devices", isOn: Binding(
                    get: { link.remoteAccess },
                    set: { link.setRemoteAccess($0) }
                ))
                .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(theme.unread)
                .disabled(!link.hasScope)
            }
            theme.hairline.frame(height: 1).padding(.horizontal, 14)
            row("Full access", "Read Mac data, edit files and run commands without asking.") {
                Toggle("Full access", isOn: Binding(
                    get: { link.fullAccess },
                    set: { enabled in
                        link.setFullAccess(enabled)
                        if enabled {
                            Task { await permissions.requestAllUpfront() }
                        }
                    }
                ))
                .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(theme.unread)
                .disabled(!link.hasScope)
            }
            if link.hasScope {
                permissionsSection
            }
            if link.storageFailed || !link.hasScope {
                Text(link.storageFailed ? "Couldn’t save to Keychain." : "Update Hermes on your server to use this.")
                    .font(.system(size: 12)).foregroundStyle(theme.secondaryText)
                    .padding(.horizontal, 14).padding(.bottom, 12)
            }
        }
        .privacySensitive()
        .onAppear { permissions.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
        }
    }

    @ViewBuilder private var permissionsSection: some View {
        let missing = permissions.missing
        if !missing.isEmpty || permissions.isRequesting {
            theme.hairline.frame(height: 1).padding(.horizontal, 14)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(permissions.isRequesting ? "Requesting macOS permissions…" : "macOS permissions needed")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                    Spacer(minLength: 0)
                    let promptable = missing.filter { $0.canPromptNatively && permissions.status(for: $0) == .notRequested }
                    if !permissions.isRequesting, promptable.count > 1 {
                        pill("Allow All") { Task { await permissions.requestAllUpfront() } }
                    }
                }
                ForEach(missing) { item in
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title)
                                .font(.system(size: 13))
                                .foregroundStyle(theme.text)
                            Text(item.detail)
                                .font(.system(size: 11))
                                .foregroundStyle(theme.secondaryText)
                        }
                        Spacer(minLength: 0)
                        let state = permissions.status(for: item)
                        if item.canPromptNatively && state == .notRequested {
                            pill("Allow") { Task { await permissions.request(item) } }
                                .disabled(permissions.isRequesting)
                        } else {
                            pill("Open Settings") { permissions.openSettings(for: item) }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private func row(_ name: String, _ description: String, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.system(size: 14)).foregroundStyle(theme.text)
                if !description.isEmpty {
                    Text(verbatim: description).font(.system(size: 12)).foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            action()
        }.padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func pill(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(name).font(.system(size: 13)).foregroundStyle(theme.text)
                .padding(.horizontal, 12).frame(height: 30).background(theme.raised, in: Capsule())
                .overlay(Capsule().strokeBorder(theme.hairline))
        }.buttonStyle(.plain).fixedSize()
    }
}
