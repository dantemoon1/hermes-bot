import Contacts
import EventKit
import Foundation
import HermesBotCore
import HermesKit

// MARK: - Shared output and date helpers

enum MacOutput {
    static let maxBytes = 60_000
    static let shortened = "\n[Output shortened]"

    /// Cut text on a character boundary so it fits the byte budget.
    static func clip(_ text: String, maxBytes: Int, suffix: String = shortened) -> String {
        guard maxBytes > 0 else { return "" }
        guard text.utf8.count > maxBytes else { return text }
        let suffixBytes = suffix.utf8.count
        let budget = max(0, maxBytes - suffixBytes)
        var result = ""
        var used = 0
        for character in text {
            let count = character.utf8.count
            if used + count > budget { break }
            result.append(character)
            used += count
        }
        return result + suffix
    }

    /// Join blocks and keep the whole response inside the global tool output cap.
    static func join(_ parts: [String], limit: Int = maxBytes) -> String {
        guard !parts.isEmpty else { return "" }
        var result = ""
        for part in parts {
            let addition = result.isEmpty ? part : "\n" + part
            if result.utf8.count + addition.utf8.count + shortened.utf8.count <= limit {
                result += addition
                continue
            }
            let separator = result.isEmpty ? 0 : 1
            let remaining = limit - result.utf8.count - separator - shortened.utf8.count
            if remaining > 0 {
                let piece = clip(part, maxBytes: remaining, suffix: "")
                if !piece.isEmpty {
                    result += result.isEmpty ? piece : "\n" + piece
                }
            }
            return result + shortened
        }
        return result
    }

    static func flatten(_ text: String) -> String {
        let cleaned = String(text.unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\r" || scalar == "\t" || !CharacterSet.controlCharacters.contains(scalar)
        })
        return cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func excerpt(_ text: String, maxChars: Int, suffix: String = "…") -> String {
        let flat = flatten(text)
        guard flat.count > maxChars, maxChars > 0 else { return flat }
        let keep = max(0, maxChars - suffix.count)
        return String(flat.prefix(keep)) + suffix
    }

    static func excerptAround(_ text: String, phrase: String, radius: Int = 150,
                              suffix: String = "…") -> String {
        let flat = flatten(text)
        guard !flat.isEmpty else { return "" }
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let hit = flat.range(of: trimmed, options: [.caseInsensitive, .literal]) else {
            return excerpt(flat, maxChars: radius * 2)
        }
        let startOffset = flat.distance(from: flat.startIndex, to: hit.lowerBound)
        let endOffset = flat.distance(from: flat.startIndex, to: hit.upperBound)
        let left = max(0, startOffset - radius)
        let right = min(flat.count, endOffset + radius)
        let start = flat.index(flat.startIndex, offsetBy: left)
        let end = flat.index(flat.startIndex, offsetBy: right)
        var result = String(flat[start..<end])
        if left > 0 { result = "…" + result }
        if right < flat.count { result += suffix }
        return result
    }

    static func byteCount(_ count: Int64) -> String {
        let value = max(0, count)
        if value < 1024 { return "\(value) B" }
        let kb = Double(value) / 1024
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024
        if mb < 1024 { return String(format: "%.1f MB", mb) }
        return String(format: "%.1f GB", mb / 1024)
    }

    static func limit(_ requested: Int?, defaultValue: Int, maximum: Int) -> Int {
        min(max(requested ?? defaultValue, 1), maximum)
    }

    static func matches(_ text: String, _ phrase: String) -> Bool {
        guard !phrase.isEmpty else { return true }
        return text.range(of: phrase, options: [.caseInsensitive, .literal]) != nil
    }
}

enum MacDateError: Error, Equatable {
    case invalid
    case range
}

enum MacDate {
    static func parse(_ raw: String, endOfDay: Bool = false,
                      timeZone: TimeZone = .current) throws -> Date {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 128 else { throw MacDateError.invalid }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
           parts.allSatisfy({ $0.allSatisfy(\.isNumber) }),
           let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
           let start = calendar.date(from: DateComponents(year: year, month: month, day: day)),
           calendar.dateComponents([.year, .month, .day], from: start)
           == DateComponents(year: year, month: month, day: day) {
            guard endOfDay else { return start }
            guard let next = calendar.date(byAdding: .day, value: 1, to: start) else {
                throw MacDateError.invalid
            }
            return next.addingTimeInterval(-0.001)
        }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        if let date = standard.date(from: value) { return date }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        for pattern in ["yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss",
                        "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            formatter.dateFormat = pattern
            if let date = formatter.date(from: value) { return date }
        }
        throw MacDateError.invalid
    }

    static func startOfDay(for date: Date, timeZone: TimeZone = .current) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.startOfDay(for: date)
    }

    static func add(_ component: Calendar.Component, value: Int, to date: Date,
                    timeZone: TimeZone = .current) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(byAdding: component, value: value, to: date)
    }

    static func formatted(_ date: Date, format: String,
                          timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    static func stamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        formatted(date, format: "yyyy-MM-dd HH:mm", timeZone: timeZone)
    }

    static func day(_ date: Date, timeZone: TimeZone = .current) -> String {
        formatted(date, format: "yyyy-MM-dd", timeZone: timeZone)
    }
}

// MARK: - Directory reader

@MainActor enum MacDirectory {
    enum Kind: String, Codable, Sendable { case calendar, contacts, reminders }

    struct Item: Identifiable, Equatable, Codable, Sendable {
        let id: String
        let title: String
    }

    static func authorize(_ kind: Kind) async throws {
        try Task.checkCancellation()
        try checkUsageDescription(kind)
        switch kind {
        case .calendar:
            let status = EKEventStore.authorizationStatus(for: .event)
            if status == .notDetermined || status == .writeOnly {
                _ = try? await EKEventStore().requestFullAccessToEvents()
            }
        case .reminders:
            let status = EKEventStore.authorizationStatus(for: .reminder)
            if status == .notDetermined || status == .writeOnly {
                _ = try? await EKEventStore().requestFullAccessToReminders()
            }
        case .contacts:
            if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined {
                _ = try? await CNContactStore().requestAccess(for: .contacts)
            }
        }
        try checkAccess(kind)
    }

    static func choices(_ kind: Kind) async throws -> [Item] {
        try await authorize(kind)
        let items = try await list(kind)
        try checkAccess(kind)
        return items
    }

    static func search(_ words: String, kind: Kind, ids: [String]?) async throws -> [String] {
        guard ids?.isEmpty != true else { return [] }
        let query = try DirectorySearch(words, ids: ids)
        let results = try await read(query, kind: kind)
        try checkAccess(kind)
        return results
    }

    private nonisolated static func checkUsageDescription(_ kind: Kind) throws {
        let key = switch kind {
        case .calendar: "NSCalendarsFullAccessUsageDescription"
        case .reminders: "NSRemindersFullAccessUsageDescription"
        case .contacts: "NSContactsUsageDescription"
        }
        guard let reason = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Unavailable() }
    }

    // Recheck permission before and after a lookup. Keep store work off the main actor.
    private nonisolated static func checkAccess(_ kind: Kind) throws {
        try Task.checkCancellation()
        try checkUsageDescription(kind)
        switch kind {
        case .calendar:
            guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { throw Unavailable() }
        case .reminders:
            guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { throw Unavailable() }
        case .contacts:
            guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { throw Unavailable() }
        }
    }

    private nonisolated static func list(_ kind: Kind) async throws -> [Item] {
        try checkAccess(kind)
        var items: [Item] = []
        switch kind {
        case .calendar:
            let store = EKEventStore()
            for calendar in store.calendars(for: .event) {
                guard !calendar.calendarIdentifier.isEmpty, !calendar.title.isEmpty else { continue }
                items.append(Item(id: calendar.calendarIdentifier, title: calendar.title))
            }
        case .reminders:
            let store = EKEventStore()
            for list in store.calendars(for: .reminder) {
                guard !list.calendarIdentifier.isEmpty, !list.title.isEmpty else { continue }
                items.append(Item(id: list.calendarIdentifier, title: list.title))
            }
        case .contacts:
            try enumerate(CNContactStore(), ids: nil, details: false) { contact in
                if let item = DirectorySearch.item(contact) { items.append(item) }
                return true
            }
        }
        return items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private nonisolated static func read(_ query: DirectorySearch, kind: Kind) async throws -> [String] {
        try checkAccess(kind)
        switch kind {
        case .calendar:
            let store = EKEventStore()
            let calendars = store.calendars(for: .event).filter { query.allows($0.calendarIdentifier) }
            // Never construct a predicate with an empty calendar list for a stale grant.
            guard !calendars.isEmpty else { return [] }
            let window = try DirectorySearch.window(from: Date())
            let predicate = store.predicateForEvents(withStart: window.lowerBound, end: window.upperBound, calendars: calendars)
            try checkAccess(kind)
            let events = store.events(matching: predicate).lazy.compactMap { event -> DirectorySearch.Event? in
                guard let id = event.calendar?.calendarIdentifier, query.allows(id), event.status != .canceled,
                      let title = event.title, let date = event.startDate else { return nil }
                return .init(calendarID: id, title: title, start: date, allDay: event.isAllDay)
            }
            return query.events(events, during: window)
        case .contacts:
            let store = CNContactStore()
            return try query.contacts { ids, details, visit in
                try enumerate(store, ids: ids, details: details, visit: visit)
            }
        case .reminders:
            return []
        }
    }

    private nonisolated static func enumerate(_ store: CNContactStore, ids: [String]?, details: Bool,
                                             visit: (CNContact) -> Bool) throws {
        guard ids?.isEmpty != true else { return }
        try checkAccess(.contacts)
        let request = DirectorySearch.request(ids: ids, details: details)
        do {
            try store.enumerateContacts(with: request) { contact, stop in
                if Task.isCancelled || !visit(contact) { stop.pointee = true }
            }
        } catch { throw Unavailable() }
        try Task.checkCancellation()
    }

    // MARK: Rich lookups

    static func calendar(_ lookup: MacLookup, allowWrites: Bool) async throws -> String {
        try Task.checkCancellation()
        try checkAccess(.calendar)
        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let store = EKEventStore()
            if lookup.action == "create" {
                guard allowWrites else { throw Unavailable() }
                return try createCalendarEvent(lookup, store: store)
            }
            let window: (start: Date, end: Date)
            do {
                window = try CalendarPlanner.window(for: lookup)
            } catch MacDateError.range {
                return "The end date must be on or after the start date."
            } catch {
                return "Could not read the requested date range."
            }
            let calendars = store.calendars(for: .event).filter { calendar in
                let filter = lookup.filter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return filter.isEmpty || MacOutput.matches(calendar.title, filter)
            }
            guard !calendars.isEmpty else {
                return CalendarPlanner.format([], totalMatched: 0, window: window, limit: 1)
            }
            let predicate = store.predicateForEvents(withStart: window.start,
                                                     end: window.end.addingTimeInterval(0.001),
                                                     calendars: calendars)
            let events = store.events(matching: predicate).compactMap { event -> CalendarEventRecord? in
                guard event.status != .canceled, let calendar = event.calendar,
                      let title = event.title, let start = event.startDate else { return nil }
                let end = event.endDate ?? start
                return CalendarEventRecord(id: event.eventIdentifier ?? "",
                                           title: title,
                                           start: start,
                                           end: end,
                                           allDay: event.isAllDay,
                                           calendarTitle: calendar.title,
                                           location: event.location,
                                           notes: event.notes)
            }
            try checkAccess(.calendar)
            let limit = MacOutput.limit(lookup.limit, defaultValue: 50, maximum: 200)
            let matched = CalendarPlanner.filtered(events, lookup: lookup, window: window, limit: nil)
            return CalendarPlanner.format(Array(matched.prefix(limit)), totalMatched: matched.count,
                                          window: window, limit: limit)
        }.value
    }

    private nonisolated static func createCalendarEvent(_ lookup: MacLookup, store: EKEventStore) throws -> String {
        let creation: CalendarCreation
        do {
            creation = try CalendarPlanner.creation(from: lookup.payload)
        } catch let error as MacArgumentError {
            return error.message
        }
        guard let calendar = writableCalendar(named: creation.calendarName, store: store) else {
            if let name = creation.calendarName, !name.isEmpty {
                return "Calendar not found or not writable: \(name)"
            }
            return "No writable calendar is available."
        }
        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = creation.title
        event.startDate = creation.start
        event.endDate = creation.end
        event.isAllDay = creation.allDay
        event.location = creation.location
        event.notes = creation.notes
        do {
            try store.save(event, span: .thisEvent)
        } catch {
            return "Could not create the event: \(error.localizedDescription)"
        }
        let id = event.eventIdentifier ?? ""
        let start = MacDate.stamp(creation.start)
        let end = MacDate.stamp(creation.end)
        var lines = [
            "Created event",
            "Title: \(creation.title)",
            "Start: \(start)",
            "End: \(end)",
            "Calendar: \(calendar.title)",
            "ID: \(id)"
        ]
        if creation.allDay {
            lines.insert("All day: yes", at: 4)
        }
        if let location = creation.location, !location.isEmpty {
            lines.append("Location: \(location)")
        }
        return lines.joined(separator: "\n")
    }

    private nonisolated static func writableCalendar(named name: String?, store: EKEventStore) -> EKCalendar? {
        let writable = store.calendars(for: .event).filter(\.allowsContentModifications)
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return writable.first { $0.title.compare(name, options: .caseInsensitive) == .orderedSame }
        }
        if let defaultCalendar = store.defaultCalendarForNewEvents, defaultCalendar.allowsContentModifications {
            return defaultCalendar
        }
        return writable.first
    }

    static func reminders(_ lookup: MacLookup, allowWrites: Bool) async throws -> String {
        try Task.checkCancellation()
        try checkAccess(.reminders)
        let store = EKEventStore()
        switch lookup.action {
        case "create":
            guard allowWrites else { throw Unavailable() }
            return try createReminder(lookup, store: store)
        case "complete":
            guard allowWrites else { throw Unavailable() }
            return try await completeReminder(lookup, store: store)
        default:
            break
        }
        let mode = ReminderPlanner.mode(lookup)
        let predicate: NSPredicate
        switch mode {
        case .incompleteOnly:
            predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        case .completedOnly, .all:
            predicate = store.predicateForReminders(in: nil)
        }
        let reminders = await fetchReminders(store, predicate)
        try checkAccess(.reminders)
        let records = reminders.map { ReminderPlanner.record($0.reminder) }
        let selected = ReminderPlanner.select(records, lookup: lookup)
        let limit = MacOutput.limit(lookup.limit, defaultValue: 50, maximum: 200)
        return ReminderPlanner.format(Array(selected.prefix(limit)), totalMatched: selected.count, limit: limit)
    }

    private nonisolated static func createReminder(_ lookup: MacLookup, store: EKEventStore) throws -> String {
        let creation: ReminderCreation
        do {
            creation = try ReminderPlanner.creation(from: lookup.payload)
        } catch let error as MacArgumentError {
            return error.message
        }
        let lists = store.calendars(for: .reminder).filter(\.allowsContentModifications)
        let list: EKCalendar?
        if let name = creation.listName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            list = lists.first { $0.title.compare(name, options: .caseInsensitive) == .orderedSame }
            if list == nil { return "Reminders list not found: \(name)" }
        } else if let defaultList = store.defaultCalendarForNewReminders() {
            list = defaultList
        } else {
            list = lists.first
        }
        guard let list else { return "No writable reminders list is available." }
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = list
        reminder.title = creation.title
        reminder.notes = creation.notes
        if let priority = creation.priority { reminder.priority = min(max(priority, 0), 9) }
        if let due = creation.due {
            if creation.dueHasTime {
                reminder.dueDateComponents = Calendar.current.dateComponents(
                    [.year, .month, .day, .hour, .minute], from: due)
            } else {
                reminder.dueDateComponents = Calendar.current.dateComponents(
                    [.year, .month, .day], from: due)
            }
        }
        do {
            try store.save(reminder, commit: true)
        } catch {
            return "Could not create the reminder: \(error.localizedDescription)"
        }
        var lines = [
            "Created reminder",
            "Title: \(creation.title)",
            "List: \(list.title)",
            "ID: \(reminder.calendarItemIdentifier)"
        ]
        if let due = creation.due {
            lines.append("Due: \(creation.dueHasTime ? MacDate.stamp(due) : MacDate.day(due))")
        }
        return lines.joined(separator: "\n")
    }

    private nonisolated static func completeReminder(_ lookup: MacLookup,
                                                      store: EKEventStore) async throws -> String {
        let predicate = store.predicateForReminders(in: nil)
        let fetched = await fetchReminders(store, predicate).map(\.reminder)
        let records = fetched.map(ReminderPlanner.record)
        let selected: ReminderRecord
        do {
            selected = try ReminderPlanner.completionTarget(records, lookup: lookup)
        } catch let error as MacArgumentError {
            return error.message
        }
        guard let reminder = fetched.first(where: { $0.calendarItemIdentifier == selected.id }) else {
            return "Reminder not found: \(selected.title)"
        }
        reminder.isCompleted = true
        do {
            try store.save(reminder, commit: true)
        } catch {
            return "Could not complete the reminder: \(error.localizedDescription)"
        }
        return "Completed reminder: \(selected.title)\nList: \(selected.listTitle)\nID: \(selected.id)"
    }

    private struct ReminderBox: @unchecked Sendable {
        let reminder: EKReminder
    }

    private nonisolated static func fetchReminders(_ store: EKEventStore,
                                                   _ predicate: NSPredicate) async -> [ReminderBox] {
        await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { reminders in
                continuation.resume(returning: (reminders ?? []).map(ReminderBox.init(reminder:)))
            }
        }
    }

    static func contacts(_ lookup: MacLookup) async throws -> String {
        try Task.checkCancellation()
        try checkAccess(.contacts)
        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let store = CNContactStore()
            let limit = MacOutput.limit(lookup.limit, defaultValue: 25, maximum: 100)
            let words = lookup.words.trimmingCharacters(in: .whitespacesAndNewlines)
            var records: [ContactRecord] = []
            do {
                try enumerateFullContacts(store, includeNote: true) { contact in
                    if let record = ContactPlanner.record(from: contact) { records.append(record) }
                    return records.count < 20_000
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                // Reading the note requires a restricted entitlement on macOS. Fall
                // back to the rest of the card instead of failing the lookup.
                records.removeAll()
                do {
                    try enumerateFullContacts(store, includeNote: false) { contact in
                        if let record = ContactPlanner.record(from: contact) { records.append(record) }
                        return records.count < 20_000
                    }
                } catch {
                    throw Unavailable()
                }
            }
            try checkAccess(.contacts)
            let selection = ContactPlanner.select(records, words: words, limit: limit)
            return ContactPlanner.format(selection.matches, totalMatched: selection.total, limit: limit)
        }.value
    }

    private nonisolated static func enumerateFullContacts(_ store: CNContactStore, includeNote: Bool,
                                                        visit: (CNContact) -> Bool) throws {
        try checkAccess(.contacts)
        let request = ContactPlanner.request(includeNote: includeNote)
        do {
            try store.enumerateContacts(with: request) { contact, stop in
                if Task.isCancelled || !visit(contact) { stop.pointee = true }
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw Unavailable()
        }
        try Task.checkCancellation()
    }
}

private struct Unavailable: Error {}

private struct MacArgumentError: Error {
    let message: String
}

// MARK: - Calendar planning

struct CalendarEventRecord: Equatable, Sendable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let allDay: Bool
    let calendarTitle: String
    let location: String?
    let notes: String?
}

struct CalendarCreation: Equatable, Sendable {
    let title: String
    let start: Date
    let end: Date
    let allDay: Bool
    let calendarName: String?
    let location: String?
    let notes: String?
}

enum CalendarPlanner {
    static func window(for lookup: MacLookup, now: Date = Date(),
                       timeZone: TimeZone = .current) throws -> (start: Date, end: Date) {
        let start: Date
        if let raw = lookup.start {
            start = try MacDate.parse(raw, endOfDay: false, timeZone: timeZone)
        } else {
            start = MacDate.startOfDay(for: now, timeZone: timeZone)
        }
        let end: Date
        if let rawEnd = lookup.end {
            end = try MacDate.parse(rawEnd, endOfDay: true, timeZone: timeZone)
        } else {
            let wordsEmpty = lookup.words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if wordsEmpty {
                end = MacDate.add(.day, value: 14, to: start, timeZone: timeZone) ?? start
            } else {
                end = MacDate.add(.year, value: 1, to: start, timeZone: timeZone) ?? start
            }
        }
        guard end >= start else { throw MacDateError.range }
        return (start, end)
    }

    static func filtered(_ events: [CalendarEventRecord], lookup: MacLookup,
                         window: (start: Date, end: Date), limit: Int?) -> [CalendarEventRecord] {
        let calendarFilter = lookup.filter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let words = lookup.words.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = events.filter { event in
            // Include events that overlap the window (e.g. multi-day or in-progress events),
            // while excluding events that ended exactly at window.start.
            guard event.start <= window.end,
                  event.start >= window.start || event.end > window.start else { return false }
            if !calendarFilter.isEmpty, !MacOutput.matches(event.calendarTitle, calendarFilter) { return false }
            if !words.isEmpty {
                let fields = [event.title, event.location ?? "", event.notes ?? "", event.calendarTitle]
                guard fields.contains(where: { MacOutput.matches($0, words) }) else { return false }
            }
            return true
        }.sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
        if let limit { return Array(matches.prefix(limit)) }
        return matches
    }

    static func creation(from payload: JSONValue?,
                         timeZone: TimeZone = .current) throws -> CalendarCreation {
        guard let payload else { throw MacArgumentError(message: "Missing event details.") }
        let title = payload["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { throw MacArgumentError(message: "Event title is required.") }
        guard let startText = payload["start"]?.stringValue else {
            throw MacArgumentError(message: "Event start is required (ISO 8601).")
        }
        let start: Date
        do {
            start = try MacDate.parse(startText, endOfDay: false, timeZone: timeZone)
        } catch {
            throw MacArgumentError(message: "Event start is not a valid date: \(startText)")
        }
        let end: Date
        if let endText = payload["end"]?.stringValue, !endText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                end = try MacDate.parse(endText, endOfDay: false, timeZone: timeZone)
            } catch {
                throw MacArgumentError(message: "Event end is not a valid date: \(endText)")
            }
        } else {
            end = start.addingTimeInterval(3600)
        }
        guard end > start else { throw MacArgumentError(message: "Event end must be after the start.") }
        let allDay = payload["all_day"]?.boolValue ?? false
        let calendarName = payload["calendar"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let location = payload["location"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = payload["notes"]?.stringValue
        return CalendarCreation(title: title,
                                start: start,
                                end: end,
                                allDay: allDay,
                                calendarName: calendarName?.isEmpty == true ? nil : calendarName,
                                location: location?.isEmpty == true ? nil : location,
                                notes: notes?.isEmpty == true ? nil : notes)
    }

    static func format(_ events: [CalendarEventRecord], totalMatched: Int?, window: (start: Date, end: Date),
                       limit: Int, timeZone: TimeZone = .current) -> String {
        let shown = Array(events.prefix(limit))
        let total = totalMatched ?? events.count
        let range = "\(MacDate.day(window.start, timeZone: timeZone)) to \(MacDate.day(window.end, timeZone: timeZone))"
        let count = "\(total) \(total == 1 ? "event" : "events")"
        var header = "Calendar events \(range) — \(count)"
        if shown.count < total { header += " (showing \(shown.count))" }
        var blocks = [header]
        if shown.isEmpty {
            blocks.append("No matching events.")
            return MacOutput.join(blocks)
        }
        for event in shown {
            var line: String
            let title = MacOutput.flatten(event.title)
            let calendar = MacOutput.flatten(event.calendarTitle)
            if event.allDay {
                line = "\(MacDate.day(event.start, timeZone: timeZone)) All Day — \(title) [\(calendar)]"
            } else if MacDate.day(event.start, timeZone: timeZone) == MacDate.day(event.end, timeZone: timeZone) {
                let start = MacDate.formatted(event.start, format: "HH:mm", timeZone: timeZone)
                let end = MacDate.formatted(event.end, format: "HH:mm", timeZone: timeZone)
                line = "\(MacDate.day(event.start, timeZone: timeZone)) \(start)–\(end) — \(title) [\(calendar)]"
            } else {
                let start = "\(MacDate.day(event.start, timeZone: timeZone)) \(MacDate.formatted(event.start, format: "HH:mm", timeZone: timeZone))"
                let end = "\(MacDate.day(event.end, timeZone: timeZone)) \(MacDate.formatted(event.end, format: "HH:mm", timeZone: timeZone))"
                line = "\(start) – \(end) — \(title) [\(calendar)]"
            }
            if let location = event.location.map(MacOutput.flatten), !location.isEmpty {
                line += "\n  Location: \(MacOutput.excerpt(location, maxChars: 240))"
            }
            if let notes = event.notes.map(MacOutput.flatten), !notes.isEmpty {
                line += "\n  Notes: \(MacOutput.excerpt(notes, maxChars: 240))"
            }
            blocks.append(line)
        }
        return MacOutput.join(blocks)
    }
}

// MARK: - Reminder planning

struct ReminderRecord: Equatable, Sendable {
    let id: String
    let title: String
    let listTitle: String
    let notes: String?
    let due: Date?
    let dueHasTime: Bool
    let isCompleted: Bool
    let priority: Int
}

struct ReminderCreation: Equatable, Sendable {
    let title: String
    let listName: String?
    let due: Date?
    let dueHasTime: Bool
    let notes: String?
    let priority: Int?
}

enum ReminderPlanner {
    enum Mode: Equatable { case incompleteOnly, completedOnly, all }

    static func mode(_ lookup: MacLookup) -> Mode {
        let filter = lookup.filter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if filter == "completed" { return .completedOnly }
        if filter == "all" || lookup.payload?["include_completed"]?.boolValue == true { return .all }
        return .incompleteOnly
    }

    static func record(_ reminder: EKReminder) -> ReminderRecord {
        let components = reminder.dueDateComponents
        var due: Date?
        if let components {
            var calendar = Calendar(identifier: .gregorian)
            if let zone = components.timeZone { calendar.timeZone = zone }
            due = calendar.date(from: components)
        }
        let hasTime = components?.hour != nil || components?.minute != nil
        return ReminderRecord(id: reminder.calendarItemIdentifier,
                              title: reminder.title ?? "",
                              listTitle: reminder.calendar?.title ?? "",
                              notes: reminder.notes,
                              due: due,
                              dueHasTime: hasTime,
                              isCompleted: reminder.isCompleted,
                              priority: reminder.priority)
    }

    static func creation(from payload: JSONValue?,
                         timeZone: TimeZone = .current) throws -> ReminderCreation {
        guard let payload else { throw MacArgumentError(message: "Missing reminder details.") }
        let title = payload["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { throw MacArgumentError(message: "Reminder title is required.") }
        let listName = payload["list"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        var due: Date?
        var dueHasTime = false
        if let dueText = payload["due"]?.stringValue, !dueText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = dueText.trimmingCharacters(in: .whitespacesAndNewlines)
            let dateOnly = trimmed.count == 10 && trimmed.filter { $0 == "-" }.count == 2
            do {
                if dateOnly {
                    due = try MacDate.parse(trimmed, endOfDay: false, timeZone: timeZone)
                } else {
                    due = try MacDate.parse(trimmed, endOfDay: false, timeZone: timeZone)
                    dueHasTime = true
                }
            } catch {
                throw MacArgumentError(message: "Reminder due date is not valid: \(dueText)")
            }
        }
        let notes = payload["notes"]?.stringValue
        let priority = payload["priority"]?.intValue
        return ReminderCreation(title: title,
                                listName: listName?.isEmpty == true ? nil : listName,
                                due: due,
                                dueHasTime: dueHasTime,
                                notes: notes?.isEmpty == true ? nil : notes,
                                priority: priority)
    }

    static func select(_ records: [ReminderRecord], lookup: MacLookup,
                       timeZone: TimeZone = .current) -> [ReminderRecord] {
        let mode = mode(lookup)
        let filter = lookup.filter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerFilter = filter.lowercased()
        let listFilter = (lowerFilter == "completed" || lowerFilter == "all") ? "" : filter
        let words = lookup.words.trimmingCharacters(in: .whitespacesAndNewlines)
        let start = lookup.start.flatMap { try? MacDate.parse($0, endOfDay: false, timeZone: timeZone) }
        let end = lookup.end.flatMap { try? MacDate.parse($0, endOfDay: true, timeZone: timeZone) }
        if let start, let end, start > end { return [] }
        let selected = records.filter { record in
            switch mode {
            case .incompleteOnly: guard !record.isCompleted else { return false }
            case .completedOnly: guard record.isCompleted else { return false }
            case .all: break
            }
            if !listFilter.isEmpty, !MacOutput.matches(record.listTitle, listFilter) { return false }
            if start != nil || end != nil {
                guard let due = record.due else { return false }
                if let start, due < start { return false }
                if let end, due > end { return false }
            }
            if !words.isEmpty {
                let fields = [record.title, record.notes ?? ""]
                guard fields.contains(where: { MacOutput.matches($0, words) }) else { return false }
            }
            return true
        }
        return selected.sorted { lhs, rhs in
            if lhs.isCompleted != rhs.isCompleted { return !lhs.isCompleted }
            switch (lhs.due, rhs.due) {
            case let (left?, right?):
                if left != right { return left < right }
            case (nil, _?): return false
            case (_?, nil): return true
            default: break
            }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    static func format(_ records: [ReminderRecord], totalMatched: Int?, limit: Int,
                       timeZone: TimeZone = .current) -> String {
        let shown = Array(records.prefix(limit))
        let total = totalMatched ?? records.count
        var header = "Reminders — \(total) \(total == 1 ? "reminder" : "reminders")"
        if shown.count < total { header += " (showing \(shown.count))" }
        var blocks = [header]
        if shown.isEmpty {
            blocks.append("No matching reminders.")
            return MacOutput.join(blocks)
        }
        for record in shown {
            let status = record.isCompleted ? "[x]" : "[ ]"
            var line = "\(status) \(MacOutput.flatten(record.title))"
            let list = MacOutput.flatten(record.listTitle)
            if !list.isEmpty { line += " — \(list)" }
            if let due = record.due {
                let date = record.dueHasTime ? MacDate.stamp(due, timeZone: timeZone)
                    : MacDate.day(due, timeZone: timeZone)
                line += " · due \(date)"
            }
            if record.priority > 0 { line += " · priority \(record.priority)" }
            line += " · ID: \(record.id)"
            if let notes = record.notes.map(MacOutput.flatten), !notes.isEmpty {
                line += "\n  Notes: \(MacOutput.excerpt(notes, maxChars: 240))"
            }
            blocks.append(line)
        }
        return MacOutput.join(blocks)
    }

    static func completionTarget(_ records: [ReminderRecord], lookup: MacLookup) throws -> ReminderRecord {
        let listRaw = lookup.payload?["list"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? lookup.filter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerList = listRaw.lowercased()
        let listFilter = (lowerList == "completed" || lowerList == "all") ? "" : listRaw
        let scoped = listFilter.isEmpty ? records : records.filter { MacOutput.matches($0.listTitle, listFilter) }
        if let id = lookup.payload?["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !id.isEmpty {
            let exact = scoped.filter { $0.id == id }
            if exact.count == 1 { return exact[0] }
            if exact.count > 1 { throw MacArgumentError(message: "Multiple reminders share that ID.") }
            throw MacArgumentError(message: "Reminder not found: \(id)")
        }
        let title = lookup.payload?["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let words = lookup.words.trimmingCharacters(in: .whitespacesAndNewlines)
        let selector = !title.isEmpty ? title : words
        guard !selector.isEmpty else {
            throw MacArgumentError(message: "Specify a reminder title or ID to complete.")
        }
        // Only match incomplete reminders by title so completed recurring entries don't cause ambiguity.
        let open = scoped.filter { !$0.isCompleted }
        let exact = open.filter { $0.title.compare(selector, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        if exact.count == 1 { return exact[0] }
        if exact.count > 1 { throw MacArgumentError(message: "More than one reminder matches \"\(selector)\". Use its ID.") }
        let partial = open.filter { MacOutput.matches($0.title, selector) }
        if partial.count == 1 { return partial[0] }
        if partial.count > 1 { throw MacArgumentError(message: "More than one reminder matches \"\(selector)\". Use its ID.") }
        throw MacArgumentError(message: "Reminder not found: \(selector)")
    }
}

// MARK: - Contacts planning

struct ContactRecord: Equatable, Sendable {
    let id: String
    let name: String
    let nickname: String?
    let organization: String?
    let jobTitle: String?
    let emails: [String]
    let phones: [String]
    let addresses: [String]
    let birthday: String?
    let note: String?
}

enum ContactPlanner {
    static func request(ids: [String]? = nil, includeNote: Bool = true) -> CNContactFetchRequest {
        var keys: [CNKeyDescriptor] = [
            CNContactIdentifierKey as NSString,
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactNicknameKey as NSString,
            CNContactOrganizationNameKey as NSString,
            CNContactJobTitleKey as NSString,
            CNContactEmailAddressesKey as NSString,
            CNContactPhoneNumbersKey as NSString,
            CNContactPostalAddressesKey as NSString,
            CNContactBirthdayKey as NSString
        ]
        if includeNote { keys.append(CNContactNoteKey as NSString) }
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.unifyResults = false
        if let ids { request.predicate = CNContact.predicateForContacts(withIdentifiers: ids) }
        return request
    }

    static func record(from contact: CNContact) -> ContactRecord? {
        guard !contact.identifier.isEmpty else { return nil }
        let fullName = CNContactFormatter.string(from: contact, style: .fullName)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let nickname = contact.isKeyAvailable(CNContactNicknameKey)
            ? contact.nickname.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let organization = contact.isKeyAvailable(CNContactOrganizationNameKey)
            ? contact.organizationName.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let jobTitle = contact.isKeyAvailable(CNContactJobTitleKey)
            ? contact.jobTitle.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let name = !fullName.isEmpty ? fullName
            : (!organization.isEmpty ? organization : (!nickname.isEmpty ? nickname : "(No Name)"))
        let emails: [String] = contact.isKeyAvailable(CNContactEmailAddressesKey)
            ? contact.emailAddresses.compactMap { value in
                let text = (value.value as String).trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : MacOutput.flatten(text)
            } : []
        let phones: [String] = contact.isKeyAvailable(CNContactPhoneNumbersKey)
            ? contact.phoneNumbers.compactMap { value in
                let text = value.value.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : MacOutput.flatten(text)
            } : []
        var addresses: [String] = []
        if contact.isKeyAvailable(CNContactPostalAddressesKey) {
            for value in contact.postalAddresses {
                let formatted = CNPostalAddressFormatter.string(from: value.value, style: .mailingAddress)
                let clean = MacOutput.flatten(formatted)
                if !clean.isEmpty { addresses.append(clean) }
            }
        }
        var birthday: String?
        if contact.isKeyAvailable(CNContactBirthdayKey), let components = contact.birthday {
            let year = components.year.map { String(format: "%04d", $0) }
            let month = components.month.map { String(format: "%02d", $0) }
            let day = components.day.map { String(format: "%02d", $0) }
            let parts = [year, month, day].compactMap { $0 }
            if !parts.isEmpty { birthday = parts.joined(separator: "-") }
        }
        let note: String? = contact.isKeyAvailable(CNContactNoteKey)
            ? contact.note.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil
        return ContactRecord(id: contact.identifier,
                             name: name,
                             nickname: nickname.isEmpty ? nil : nickname,
                             organization: organization.isEmpty ? nil : organization,
                             jobTitle: jobTitle.isEmpty ? nil : jobTitle,
                             emails: emails,
                             phones: phones,
                             addresses: addresses,
                             birthday: birthday,
                             note: note)
    }

    static func select(_ records: [ContactRecord], words: String, limit: Int) -> (matches: [ContactRecord], total: Int) {
        let phrase = words.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = records.filter { record in
            guard !phrase.isEmpty else { return true }
            var fields = [record.name]
            if let value = record.nickname { fields.append(value) }
            if let value = record.organization { fields.append(value) }
            if let value = record.jobTitle { fields.append(value) }
            fields += record.emails
            fields += record.phones
            return fields.contains { MacOutput.matches($0, phrase) }
        }.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.id < rhs.id
        }
        return (Array(matched.prefix(limit)), matched.count)
    }

    static func format(_ records: [ContactRecord], totalMatched: Int?, limit: Int) -> String {
        let shown = Array(records.prefix(limit))
        let total = totalMatched ?? records.count
        var header = "Contacts — \(total) \(total == 1 ? "contact" : "contacts")"
        if shown.count < total { header += " (showing \(shown.count))" }
        var blocks = [header]
        if shown.isEmpty {
            blocks.append("No matching contacts.")
            return MacOutput.join(blocks)
        }
        for record in shown {
            var lines = [MacOutput.flatten(record.name)]
            var role: [String] = []
            if let org = record.organization { role.append(MacOutput.flatten(org)) }
            if let job = record.jobTitle { role.append(MacOutput.flatten(job)) }
            if !role.isEmpty { lines.append("  Organization: \(role.joined(separator: " · "))") }
            if let nickname = record.nickname { lines.append("  Nickname: \(MacOutput.flatten(nickname))") }
            if !record.emails.isEmpty { lines.append("  Email: \(record.emails.joined(separator: ", "))") }
            if !record.phones.isEmpty { lines.append("  Phone: \(record.phones.joined(separator: ", "))") }
            if let birthday = record.birthday { lines.append("  Birthday: \(birthday)") }
            if !record.addresses.isEmpty {
                lines.append("  Address: \(record.addresses.joined(separator: " | "))")
            }
            if let note = record.note {
                lines.append("  Note: \(MacOutput.excerpt(note, maxChars: 300))")
            }
            lines.append("  ID: \(record.id)")
            blocks.append(lines.joined(separator: "\n"))
        }
        return MacOutput.join(blocks)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Legacy directory search (Bot Chat picker and scoped reads)

struct DirectorySearch {
    private let phrase: String
    private let ids: [String]?
    private let allowed: Set<Data>?

    init(_ words: String, ids: [String]?) throws {
        guard words.utf8.count <= 512, words.count <= 120,
              words.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              ids?.contains(where: { $0.isEmpty || $0.utf8.contains(0) }) != true else { throw Unavailable() }
        phrase = words.trimmingCharacters(in: .whitespaces)
        guard !phrase.isEmpty else { throw Unavailable() }
        self.ids = ids
        // Framework identifiers are opaque. Don't normalize or compare them as names.
        allowed = ids.map { Set($0.map { Data($0.utf8) }) }
    }

    func allows(_ id: String?) -> Bool {
        guard let id, !id.isEmpty else { return false }
        return allowed?.contains(Data(id.utf8)) ?? true
    }

    private func matches(_ title: String) -> Bool {
        title.range(of: phrase, options: [.caseInsensitive, .literal]) != nil
    }

    struct Event {
        let calendarID: String
        let title: String
        let start: Date
        let allDay: Bool
    }

    static func window(from start: Date) throws -> Range<Date> {
        guard let end = Calendar.current.date(byAdding: .year, value: 1, to: start) else { throw Unavailable() }
        return start..<end
    }

    func events(_ events: some Sequence<Event>, during window: Range<Date>) -> [String] {
        // EventKit can return events which only overlap the window.
        events.filter { allows($0.calendarID) && window.contains($0.start) && matches($0.title) }
            .sorted { $0.start < $1.start }
            .prefix(3).map { event in
                let when = event.start.formatted(date: .abbreviated, time: event.allDay ? .omitted : .shortened)
                return Self.excerpt("\(when) — \(event.title)")
            }
    }

    static func request(ids: [String]?, details: Bool) -> CNContactFetchRequest {
        var keys: [CNKeyDescriptor] = [CNContactIdentifierKey as NSString,
                                       CNContactFormatter.descriptorForRequiredKeys(for: .fullName)]
        if details { keys += [CNContactEmailAddressesKey as NSString, CNContactPhoneNumbersKey as NSString] }
        let request = CNContactFetchRequest(keysToFetch: keys)
        // Use the same individual card identifiers in the picker and both reads.
        request.unifyResults = false
        if let ids { request.predicate = CNContact.predicateForContacts(withIdentifiers: ids) }
        return request
    }

    static func item(_ contact: CNContact) -> MacDirectory.Item? {
        guard !contact.identifier.isEmpty,
              let title = CNContactFormatter.string(from: contact, style: .fullName), !title.isEmpty else { return nil }
        return .init(id: contact.identifier, title: title)
    }

    func contacts(fetch: ([String]?, Bool, (CNContact) -> Bool) throws -> Void) throws -> [String] {
        guard ids?.isEmpty != true else { return [] }
        var hits = [Data: MacDirectory.Item]()
        try fetch(ids, false) { contact in
            if allows(contact.identifier), let item = Self.item(contact), matches(item.title) {
                hits[Data(item.id.utf8)] = item
            }
            return hits.count < 3
        }
        guard !hits.isEmpty else { return [] }

        // Fetch details only for literal name matches. Recheck identity and name
        // in case a card changed or was linked between the two reads.
        var results = [String]()
        try fetch(hits.values.map(\.id), true) { contact in
            guard let hit = hits.removeValue(forKey: Data(contact.identifier.utf8)),
                  Self.item(contact) == hit else { return !hits.isEmpty }
            var line = Self.excerpt(hit.title)
            guard !line.isEmpty else { return !hits.isEmpty }
            for detail in [contact.emailAddresses.first?.value as String?, contact.phoneNumbers.first?.value.stringValue] {
                guard let detail, !detail.isEmpty, detail.utf8.count <= 1200,
                      detail.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { continue }
                let next = line + " · " + detail
                if next.utf8.count <= 1200 && next.count <= 300 { line = next }
            }
            results.append(line)
            return !hits.isEmpty
        }
        return results
    }

    private static func excerpt(_ text: String) -> String {
        var result = ""
        for character in text.prefix(300) {
            guard result.utf8.count + character.utf8.count <= 1200 else { break }
            result.append(character.isNewline ? " " : character)
        }
        return result
    }
}
