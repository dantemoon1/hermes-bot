import Foundation

public enum DeviceContactField: Sendable, Equatable { case email, phone }

/// Only operations a foreground device can execute for a direct request.
public enum DeviceAction: Sendable, Equatable {
    case availability(start: Date, end: Date, minutes: Int)
    case events(start: Date, end: Date)
    case contact(name: String, field: DeviceContactField)
    case reminders(list: String?)
    case addReminder(title: String, list: String?)

    public var isRead: Bool { if case .addReminder = self { false } else { true } }

    public var source: DeviceConnections.Source {
        switch self {
        case .availability, .events: .calendar
        case .contact: .contacts
        case .reminders, .addReminder: .reminders
        }
    }
}

public enum DeviceOutcome: Sendable, Equatable {
    case answer(String)
    case added(list: String, token: String)
    case ambiguous, missing, unavailable, unchanged, uncertain
}

@MainActor public protocol DeviceSourceStore: AnyObject {
    func permission(_ source: DeviceConnections.Source) -> DeviceConnections.Permission
    func request(_ source: DeviceConnections.Source) async
    func perform(_ action: DeviceAction, valid: @escaping @MainActor () -> Bool) async -> DeviceOutcome
    func undo(_ token: String, valid: @escaping @MainActor () -> Bool) async -> Bool
}
