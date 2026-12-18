import AppKit
import Contacts
import EventKit
import Foundation
import Observation

/// Tracks and requests the macOS privacy permissions used by Hermie's Mac tools.
/// Requesting up front when Full access is turned on avoids mid-chat TCC prompts
/// that cannot be clicked once the user walks away from the Mac.
@Observable @MainActor final class MacPermissions {
    static let shared = MacPermissions()

    enum Item: String, CaseIterable, Identifiable, Sendable {
        case fullDiskAccess = "full_disk_access"
        case calendar
        case reminders
        case contacts
        case notes

        var id: String { rawValue }

        var title: String {
            switch self {
            case .fullDiskAccess: "Full Disk Access"
            case .calendar: "Calendar"
            case .reminders: "Reminders"
            case .contacts: "Contacts"
            case .notes: "Notes"
            }
        }

        var detail: String {
            switch self {
            case .fullDiskAccess: "Messages, files and shell (requires relaunch)"
            case .calendar: "Read and create events"
            case .reminders: "Read, create and complete reminders"
            case .contacts: "Look up contacts"
            case .notes: "Read and search Apple Notes"
            }
        }

        var settingsURL: URL? {
            let suffix = switch self {
            case .fullDiskAccess: "Privacy_AllFiles"
            case .calendar: "Privacy_Calendars"
            case .reminders: "Privacy_Reminders"
            case .contacts: "Privacy_Contacts"
            case .notes: "Privacy_Automation"
            }
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(suffix)")
        }

        /// Native macOS APIs can prompt directly for everything except Full Disk Access.
        var canPromptNatively: Bool { self != .fullDiskAccess }
    }

    enum Status: String, Equatable, Sendable {
        case granted
        case notRequested = "not_requested"
        case denied
        case needsSystemSettings = "needs_system_settings"

        var isGranted: Bool { self == .granted }
    }

    struct Provider: Sendable {
        let check: @MainActor () -> [Item: Status]
        let request: @MainActor (Item) async -> Status
        let probeFolders: @MainActor () async -> Void
        let openSettings: @MainActor (Item) -> Void
    }

    private let provider: Provider
    private(set) var statuses: [Item: Status] = [:]
    private(set) var isRequesting = false

    init(provider: Provider = .live) {
        self.provider = provider
        refresh()
    }

    func status(for item: Item) -> Status {
        statuses[item] ?? .notRequested
    }

    var missing: [Item] {
        Item.allCases.filter { !status(for: $0).isGranted }
    }

    var allGranted: Bool {
        missing.isEmpty
    }

    func refresh() {
        statuses = provider.check()
    }

    /// Sequentially triggers every native macOS permission dialog not yet decided,
    /// then probes protected folders if Full Disk Access is not yet enabled.
    func requestAllUpfront() async {
        guard !isRequesting else { return }
        isRequesting = true
        defer {
            isRequesting = false
            refresh()
        }
        refresh()
        for item in [Item.calendar, .reminders, .contacts, .notes] {
            if status(for: item) == .notRequested {
                let updated = await provider.request(item)
                statuses[item] = updated
            }
        }
        if !status(for: .fullDiskAccess).isGranted {
            await provider.probeFolders()
        }
    }

    func request(_ item: Item) async {
        guard !isRequesting else { return }
        if !item.canPromptNatively || status(for: item) == .denied || status(for: item) == .needsSystemSettings {
            provider.openSettings(item)
            return
        }
        isRequesting = true
        defer {
            isRequesting = false
            refresh()
        }
        let updated = await provider.request(item)
        statuses[item] = updated
    }

    func openSettings(for item: Item) {
        provider.openSettings(item)
    }

    func statusJSON(fullAccess: Bool, remoteAccess: Bool = true) -> String {
        refresh()
        var permMap = [String: String]()
        for item in Item.allCases {
            permMap[item.rawValue] = status(for: item).rawValue
        }
        let payload: [String: Any] = [
            "connected": true,
            "full_access": fullAccess,
            "remote_access": remoteAccess,
            "permissions": permMap,
            "all_permissions_granted": allGranted,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"connected":true,"full_access":\#(fullAccess)}"#
        }
        return text
    }
}

extension MacPermissions.Provider {
    static var live: Self {
        Self(
            check: {
                var result = [MacPermissions.Item: MacPermissions.Status]()
                result[.fullDiskAccess] = checkFullDiskAccess() ? .granted : .needsSystemSettings
                result[.calendar] = checkCalendar()
                result[.reminders] = checkReminders()
                result[.contacts] = checkContacts()
                result[.notes] = checkNotesAutomation()
                return result
            },
            request: { item in
                switch item {
                case .calendar:
                    guard hasUsageDescription("NSCalendarsFullAccessUsageDescription") else { return .denied }
                    _ = try? await EKEventStore().requestFullAccessToEvents()
                    return checkCalendar()
                case .reminders:
                    guard hasUsageDescription("NSRemindersFullAccessUsageDescription") else { return .denied }
                    _ = try? await EKEventStore().requestFullAccessToReminders()
                    return checkReminders()
                case .contacts:
                    guard hasUsageDescription("NSContactsUsageDescription") else { return .denied }
                    _ = try? await CNContactStore().requestAccess(for: .contacts)
                    return checkContacts()
                case .notes:
                    guard hasUsageDescription("NSAppleEventsUsageDescription") else { return .denied }
                    return await requestNotesAutomation()
                case .fullDiskAccess:
                    if let url = item.settingsURL { NSWorkspace.shared.open(url) }
                    return checkFullDiskAccess() ? .granted : .needsSystemSettings
                }
            },
            probeFolders: {
                guard hasUsageDescription("NSDesktopFolderUsageDescription"),
                      hasUsageDescription("NSDocumentsFolderUsageDescription"),
                      hasUsageDescription("NSDownloadsFolderUsageDescription") else { return }
                let home = FileManager.default.homeDirectoryForCurrentUser
                let folders = ["Desktop", "Documents", "Downloads"].map { home.appending(path: $0) }
                await Task.detached(priority: .userInitiated) {
                    for folder in folders {
                        _ = try? FileManager.default.contentsOfDirectory(
                            at: folder,
                            includingPropertiesForKeys: nil,
                            options: [.skipsHiddenFiles]
                        )
                    }
                }.value
            },
            openSettings: { item in
                if let url = item.settingsURL { NSWorkspace.shared.open(url) }
            }
        )
    }

    private static func hasUsageDescription(_ key: String) -> Bool {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func checkFullDiskAccess() -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appending(path: "Library/Messages/chat.db").path,
            home.appending(path: "Library/Application Support/com.apple.TCC/TCC.db").path,
            "/Library/Application Support/com.apple.TCC/TCC.db",
        ]
        for path in candidates {
            let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
            if fd >= 0 {
                close(fd)
                return true
            }
            if errno == EPERM || errno == EACCES {
                return false
            }
        }
        return false
    }

    private static func checkCalendar() -> MacPermissions.Status {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: .granted
        case .notDetermined, .writeOnly: .notRequested
        default: .denied
        }
    }

    private static func checkReminders() -> MacPermissions.Status {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess: .granted
        case .notDetermined, .writeOnly: .notRequested
        default: .denied
        }
    }

    private static func checkContacts() -> MacPermissions.Status {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: .granted
        case .notDetermined: .notRequested
        default: .denied
        }
    }

    private static func checkNotesAutomation() -> MacPermissions.Status {
        let descriptor: NSAppleEventDescriptor
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Notes").first,
           !app.isTerminated {
            descriptor = NSAppleEventDescriptor(processIdentifier: app.processIdentifier)
        } else {
            descriptor = NSAppleEventDescriptor(bundleIdentifier: "com.apple.Notes")
        }
        guard let aeDesc = descriptor.aeDesc else { return .notRequested }
        let code = AEDeterminePermissionToAutomateTarget(
            aeDesc, AEEventClass(kAECoreSuite), AEEventID(kAEGetData), false
        )
        switch code {
        case noErr: return .granted
        case OSStatus(errAEEventNotPermitted): return .denied
        default: return .notRequested
        }
    }

    /// Launches Notes quietly if needed and triggers the macOS Automation prompt off the main thread.
    @MainActor private static func requestNotesAutomation() async -> MacPermissions.Status {
        var pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Notes")
            .first(where: { !$0.isTerminated })?.processIdentifier
        if pid == nil {
            let notesURL = URL(filePath: "/System/Applications/Notes.app")
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.hides = true
            if let app = try? await NSWorkspace.shared.openApplication(at: notesURL, configuration: config) {
                pid = app.processIdentifier
                // Give Notes a brief moment to register its Apple Event port.
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
        let targetPID = pid
        let code: OSStatus = await Task.detached(priority: .userInitiated) {
            let descriptor = targetPID.map { NSAppleEventDescriptor(processIdentifier: $0) }
                ?? NSAppleEventDescriptor(bundleIdentifier: "com.apple.Notes")
            guard let aeDesc = descriptor.aeDesc else { return OSStatus(errAEEventNotPermitted) }
            return AEDeterminePermissionToAutomateTarget(
                aeDesc, AEEventClass(kAECoreSuite), AEEventID(kAEGetData), true
            )
        }.value
        switch code {
        case noErr: return .granted
        case OSStatus(errAEEventNotPermitted): return .denied
        default: return .notRequested
        }
    }
}
