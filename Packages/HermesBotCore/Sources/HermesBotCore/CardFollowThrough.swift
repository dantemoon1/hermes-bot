import Foundation
import HermesBotUI
import HermesKit
import Observation

/// A confirmed action card's structured Calendar payload.
/// Only confirmed timed cards that were not already scheduled (such as reservations)
/// produce an event; `.schedule` cards are already on the calendar once confirmed.
public struct CardCalendarEvent: Equatable, Sendable {
    public static let defaultReservationDuration: TimeInterval = 90 * 60

    public let reference: String
    public let title: String
    public let start: Date
    public let end: Date
    public let timeZone: TimeZone
    public let notes: String?
    public let url: URL

    public static func url(for reference: String, target: PushTarget? = nil) -> URL? {
        let lower = reference.lowercased()
        guard ReplyActions.isReference(lower) else { return nil }
        var components = URLComponents()
        components.scheme = "hermie-work"
        components.host = "card"
        components.path = "/\(lower)"
        switch target {
        case .bot(let id) where !id.isEmpty:
            components.queryItems = [URLQueryItem(name: "bot", value: id)]
        case .chat(let id, let root) where !id.isEmpty:
            var items = [URLQueryItem(name: "chat", value: id)]
            if let root, !root.isEmpty { items.append(URLQueryItem(name: "root", value: root)) }
            components.queryItems = items
        default:
            break
        }
        return components.url
    }

    /// Parses the 12-hex card reference from a `hermie-work://card/<ref>` URL.
    public static func reference(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "hermie-work",
              url.host?.lowercased() == "card" else { return nil }
        let ref = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        return ReplyActions.isReference(ref) ? ref : nil
    }

    /// Parses the optional conversation target from a `hermie-work://card/<ref>` URL.
    public static func target(from url: URL) -> PushTarget? {
        guard reference(from: url) != nil,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        if let bot = items.first(where: { $0.name == "bot" })?.value, !bot.isEmpty {
            return .bot(bot)
        }
        if let chat = items.first(where: { $0.name == "chat" })?.value, !chat.isEmpty {
            let root = items.first(where: { $0.name == "root" })?.value.flatMap { $0.isEmpty ? nil : $0 }
            return .chat(chat, root: root)
        }
        return nil
    }

    public init?(proposal: ReplyActions.Proposal, target: PushTarget? = nil, localTimeZone: TimeZone = .current) {
        self.init(
            format: proposal.format,
            values: proposal.values,
            reference: proposal.reference,
            target: target,
            localTimeZone: localTimeZone
        )
    }

    public init?(
        format: ReplyPresentation,
        values: [String],
        reference: String,
        target: PushTarget? = nil,
        localTimeZone: TimeZone = .current
    ) {
        let lower = reference.lowercased()
        guard format == .reservation,
              values.count == 3,
              let url = Self.url(for: lower, target: target),
              let parsed = ReplyPresentation.start(values[1], localTimeZone: localTimeZone)
        else { return nil }
        let place = values[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !place.isEmpty else { return nil }
        let guests = values[2].trimmingCharacters(in: .whitespacesAndNewlines)
        self.reference = lower
        self.title = place
        self.start = parsed.instant
        self.end = parsed.instant.addingTimeInterval(Self.defaultReservationDuration)
        self.timeZone = parsed.offset
        self.notes = guests.isEmpty ? nil : "\(guests) \(guests == "1" ? "guest" : "guests")"
        self.url = url
    }
}

/// Snapshot of an event Hermie just created, so Undo never deletes an event edited in Calendar.
public struct CardCalendarStamp: Equatable, Sendable {
    public let eventIdentifier: String
    public let title: String
    public let startDate: Date
    public let endDate: Date
    public let notes: String?
    public let location: String?
    public let url: URL?
    public let isAllDay: Bool
    public let alarmOffsets: [TimeInterval]
    public let hasRecurrence: Bool
    public let hasAttendees: Bool
    public let lastModifiedDate: Date?

    public init(
        eventIdentifier: String,
        title: String,
        startDate: Date,
        endDate: Date,
        notes: String? = nil,
        location: String? = nil,
        url: URL? = nil,
        isAllDay: Bool = false,
        alarmOffsets: [TimeInterval] = [],
        hasRecurrence: Bool = false,
        hasAttendees: Bool = false,
        lastModifiedDate: Date? = nil
    ) {
        self.eventIdentifier = eventIdentifier
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.notes = notes
        self.location = location
        self.url = url
        self.isAllDay = isAllDay
        self.alarmOffsets = alarmOffsets.sorted()
        self.hasRecurrence = hasRecurrence
        self.hasAttendees = hasAttendees
        self.lastModifiedDate = lastModifiedDate
    }

    public func matches(_ current: CardCalendarStamp) -> Bool {
        func normalized(_ text: String?) -> String {
            (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard normalized(title) == normalized(current.title),
              abs(startDate.timeIntervalSince(current.startDate)) < 1,
              abs(endDate.timeIntervalSince(current.endDate)) < 1,
              normalized(notes) == normalized(current.notes),
              normalized(location) == normalized(current.location),
              url?.absoluteString.lowercased() == current.url?.absoluteString.lowercased(),
              isAllDay == current.isAllDay,
              hasRecurrence == current.hasRecurrence,
              hasAttendees == current.hasAttendees,
              alarmOffsets.count == current.alarmOffsets.count,
              zip(alarmOffsets, current.alarmOffsets).allSatisfy({ abs($0 - $1) < 1 })
        else { return false }
        if let savedMod = lastModifiedDate, let nowMod = current.lastModifiedDate,
           abs(savedMod.timeIntervalSince(nowMod)) > 2 {
            return false
        }
        return true
    }
}

public enum CardCalendarAuthorization: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
}

public enum CardCalendarUndoResult: Equatable, Sendable {
    case removed
    case alreadyRemoved
    case edited
    case failed(String)
}

public protocol CardCalendarBackend: Sendable {
    func authorizationStatus() -> CardCalendarAuthorization
    func requestAccess() async -> Bool
    func hasExisting(for event: CardCalendarEvent) async -> Bool
    func create(_ event: CardCalendarEvent) async throws -> CardCalendarStamp
    func removeIfUnmodified(_ stamp: CardCalendarStamp) async -> CardCalendarUndoResult
}

/// Shared, platform-neutral state machine for adding confirmed cards to Apple Calendar
/// with cross-device `hermie://card/<ref>` duplicate prevention and safe Undo.
@MainActor @Observable
public final class CardCalendarStore {
    private struct Key: Hashable, Sendable {
        let scope: String
        let reference: String
    }

    @ObservationIgnored private let backend: any CardCalendarBackend
    private var states: [Key: ReplyFollowThrough.CalendarState] = [:]
    @ObservationIgnored private var stamps: [Key: CardCalendarStamp] = [:]
    @ObservationIgnored private var probed: Set<Key> = []
    @ObservationIgnored private var inFlight: Set<Key> = []
    @ObservationIgnored private var generation = 0

    public init(backend: any CardCalendarBackend) {
        self.backend = backend
    }

    public func state(for reference: String, scope: String) -> ReplyFollowThrough.CalendarState {
        states[Key(scope: scope, reference: reference.lowercased())] ?? .ready
    }

    /// Passive duplicate check when Calendar access is already granted.
    /// Never triggers an OS permission prompt. When `refresh` is true (e.g. returning to foreground),
    /// also clears `.alreadyInCalendar` / `.added(canUndo: false)` if the user deleted the event in Calendar.
    public func probe(_ event: CardCalendarEvent, scope: String, refresh: Bool = false) {
        let key = Key(scope: scope, reference: event.reference)
        guard backend.authorizationStatus() == .authorized,
              !inFlight.contains(key)
        else { return }
        let current = states[key] ?? .ready
        switch current {
        case .ready:
            if !refresh && probed.contains(key) { return }
        case .alreadyInCalendar, .added(canUndo: false):
            guard refresh else { return }
        case .saving, .added(canUndo: true), .failed:
            return
        }
        probed.insert(key)
        let currentGen = generation
        let backend = self.backend
        Task { @MainActor [weak self] in
            let exists = await backend.hasExisting(for: event)
            guard let self, self.generation == currentGen, !self.inFlight.contains(key) else { return }
            let now = self.states[key] ?? .ready
            if exists {
                if now == .ready { self.states[key] = .alreadyInCalendar }
            } else if refresh, now == .alreadyInCalendar || now == .added(canUndo: false) {
                self.states[key] = .ready
            }
        }
    }

    /// Explicit user tap: asks for Calendar access if needed, re-checks for duplicates,
    /// and creates the event once with Undo support.
    public func add(_ event: CardCalendarEvent, scope: String) {
        let key = Key(scope: scope, reference: event.reference)
        guard !inFlight.contains(key) else { return }
        switch states[key] {
        case .saving, .added, .alreadyInCalendar:
            return
        case nil, .ready, .failed:
            break
        }
        inFlight.insert(key)
        states[key] = .saving
        let currentGen = generation
        let backend = self.backend
        Task { @MainActor [weak self] in
            defer {
                if let self, self.generation == currentGen {
                    self.inFlight.remove(key)
                }
            }
            var status = backend.authorizationStatus()
            if status == .notDetermined {
                let granted = await backend.requestAccess()
                status = granted ? backend.authorizationStatus() : .denied
            }
            guard let self, self.generation == currentGen else { return }
            guard status == .authorized else {
                self.states[key] = .failed("Allow Calendar access in Settings.")
                return
            }
            if await backend.hasExisting(for: event) {
                guard self.generation == currentGen else { return }
                self.probed.insert(key)
                self.states[key] = .alreadyInCalendar
                return
            }
            guard self.generation == currentGen else { return }
            do {
                let stamp = try await backend.create(event)
                guard self.generation == currentGen else { return }
                self.stamps[key] = stamp
                self.probed.insert(key)
                self.states[key] = .added(canUndo: true)
            } catch {
                guard self.generation == currentGen else { return }
                self.states[key] = .failed("Couldn’t add to Calendar.")
            }
        }
    }

    /// Retries a failed Undo when an active stamp is still retained; otherwise runs `add`.
    public func retryOrAdd(_ event: CardCalendarEvent, scope: String) {
        let key = Key(scope: scope, reference: event.reference)
        if case .failed = states[key], stamps[key] != nil {
            undo(reference: event.reference, scope: scope)
        } else {
            add(event, scope: scope)
        }
    }

    /// Removes the event just created on this device if it has not been edited in Calendar.
    public func undo(reference: String, scope: String) {
        let key = Key(scope: scope, reference: reference.lowercased())
        guard !inFlight.contains(key), let stamp = stamps[key] else { return }
        inFlight.insert(key)
        let currentGen = generation
        let backend = self.backend
        Task { @MainActor [weak self] in
            defer {
                if let self, self.generation == currentGen {
                    self.inFlight.remove(key)
                }
            }
            let result = await backend.removeIfUnmodified(stamp)
            guard let self, self.generation == currentGen else { return }
            switch result {
            case .removed, .alreadyRemoved:
                self.stamps.removeValue(forKey: key)
                self.probed.remove(key)
                self.states[key] = .ready
            case .edited:
                self.stamps.removeValue(forKey: key)
                self.states[key] = .added(canUndo: false)
            case .failed(let message):
                self.states[key] = .failed(message)
            }
        }
    }

    public func reset() {
        generation += 1
        states.removeAll()
        stamps.removeAll()
        probed.removeAll()
        inFlight.removeAll()
    }
}

/// Pure formatting and Space-panel matching for keeping a confirmed card in Spaces.
public struct CardSpaceDetails: Equatable, Sendable {
    public struct Row: Equatable, Sendable {
        public let label: String
        public let value: String

        public init(label: String, value: String) {
            self.label = label
            self.value = value
        }
    }

    public let reference: String
    public let format: String
    public let title: String
    public let rows: [Row]

    public var filename: String { SpaceRequest.cardFilename(for: reference) }

    public init?(proposal: ReplyActions.Proposal) {
        self.init(format: proposal.format, values: proposal.values, reference: proposal.reference)
    }

    public init?(format: ReplyPresentation, values: [String], reference: String) {
        let lower = reference.lowercased()
        guard ReplyActions.isReference(lower) else { return nil }
        switch format {
        case .purchase where values.count == 6:
            let merchant = values[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !merchant.isEmpty else { return nil }
            self.reference = lower
            self.format = "order"
            self.title = merchant
            self.rows = [
                Row(label: "Merchant", value: values[0]),
                Row(label: "Items", value: values[1]),
                Row(label: "Delivery", value: values[2]),
                Row(label: "Payment", value: values[3]),
                Row(label: "Terms", value: values[4]),
                Row(label: "Total", value: values[5]),
            ]
        case .reservation where values.count == 3:
            let place = values[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !place.isEmpty else { return nil }
            self.reference = lower
            self.format = "reservation"
            self.title = place
            self.rows = [
                Row(label: "Place", value: values[0]),
                Row(label: "When", value: values[1]),
                Row(label: "Guests", value: values[2]),
            ]
        default:
            return nil
        }
    }

    public func requestMessage() -> String {
        SpaceRequest.keepCard(
            reference: reference,
            format: format,
            title: title,
            details: rows.map { ($0.label, $0.value) }
        )
    }

    public static func matchingPanel(for reference: String, in panels: [SpacePanel]) -> SpacePanel? {
        let lower = reference.lowercased()
        guard ReplyActions.isReference(lower) else { return nil }
        let targetName = SpaceRequest.cardFilename(for: lower)
        return panels.first { panel in
            let name = URL(fileURLWithPath: panel.path).lastPathComponent.lowercased()
            return name == targetName
        }
    }

    /// Extracts the 12-hex card reference only from Hermie's exact `SpaceRequest.keepCard` template.
    public static func cardReference(in text: String) -> String? {
        SpaceRequest.keptCardReference(in: text)
    }
}
