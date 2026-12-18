import Contacts
import CryptoKit
import EventKit
import Foundation
import HermesBotCore

@MainActor
final class AppleDeviceSources: DeviceSourceStore {
    func permission(_ source: DeviceConnections.Source) -> DeviceConnections.Permission {
        switch source {
        case .calendar: AppleDeviceData.permission(EKEventStore.authorizationStatus(for: .event))
        case .reminders: AppleDeviceData.permission(EKEventStore.authorizationStatus(for: .reminder))
        case .contacts: AppleDeviceData.permission(CNContactStore.authorizationStatus(for: .contacts))
        }
    }

    func request(_ source: DeviceConnections.Source) async {
        guard !Task.isCancelled, permission(source) == .unknown else { return }
        switch source {
        case .calendar: _ = try? await EKEventStore().requestFullAccessToEvents()
        case .reminders: _ = try? await EKEventStore().requestFullAccessToReminders()
        case .contacts: _ = try? await CNContactStore().requestAccess(for: .contacts)
        }
    }

    func perform(_ action: DeviceAction, valid: @escaping @MainActor () -> Bool) async -> DeviceOutcome {
        guard !Task.isCancelled, valid() else { return .unavailable }
        let source = action.source
        let access = permission(source)
        guard access == .allowed || (source == .contacts && access == .limited) else { return .unavailable }
        let result = await AppleDeviceData.run(action, valid: valid)
        // Preserve the outcome of an attempted write for local reconciliation.
        if case .addReminder = action { return result }
        guard !Task.isCancelled, valid(), permission(source) == access else { return .unavailable }
        return result
    }

    func undo(_ token: String, valid: @escaping @MainActor () -> Bool) async -> Bool {
        guard !Task.isCancelled, valid(), permission(.reminders) == .allowed else { return false }
        return await AppleDeviceData.undo(token, valid: valid)
    }
}

/// Each operation owns its store. Neither framework objects nor synchronous
/// searches cross onto the main actor.
enum AppleDeviceData {
    static func permission(_ status: EKAuthorizationStatus) -> DeviceConnections.Permission {
        switch status {
        case .notDetermined: .unknown
        case .fullAccess: .allowed
        case .denied, .writeOnly: .denied
        case .restricted: .restricted
        @unknown default: .restricted
        }
    }

    static func permission(_ status: CNAuthorizationStatus) -> DeviceConnections.Permission {
        switch status {
        case .notDetermined: .unknown
        case .authorized: .allowed
        case .limited: .limited
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .restricted
        }
    }

    @concurrent
    static func run(_ action: DeviceAction, valid: @escaping @MainActor () -> Bool) async -> DeviceOutcome {
        guard !Task.isCancelled, await valid() else { return .unavailable }
        switch action {
        case let .availability(start, end, minutes):
            return calendar(start, end, minutes: minutes)
        case let .events(start, end):
            return calendar(start, end, minutes: nil)
        case let .contact(name, field):
            return contact(name, field: field)
        case let .reminders(list):
            return await reminders(in: list, adding: nil, valid: valid)
        case let .addReminder(title, list):
            return await reminders(in: list, adding: title, valid: valid)
        }
    }

    static func label(_ value: String?) -> String {
        let raw = value ?? ""
        // Titles can originate in invitations or shared lists. Keep them
        // on one line and inert even in a reply that parses Markdown links.
        let shown = ShownText.visible(String(raw.unicodeScalars.prefix(97)), oneLine: true)
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "[", with: "［")
            .replacingOccurrences(of: "]", with: "］")
            .replacingOccurrences(of: "<", with: "‹")
            .replacingOccurrences(of: ">", with: "›")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !shown.isEmpty else { return "Untitled" }
        return String(shown.unicodeScalars.prefix(96)) + (shown.unicodeScalars.count > 96 ? "…" : "")
    }

    private static func safe(_ value: String) -> Bool {
        value.utf8.count <= 512 && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !value.contains("\t") && ShownText.visible(value, oneLine: true) == value
    }

    // MARK: Calendar

    struct Event {
        let start: Date
        let end: Date
        let allDay: Bool
        let busy: Bool
        let title: String?
    }

    private static func calendar(_ start: Date, _ end: Date, minutes: Int?) -> DeviceOutcome {
        guard start < end, end.timeIntervalSince(start) <= 366 * 86400, minutes.map({ $0 > 0 }) ?? true,
              EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return .unavailable }
        let store = EKEventStore()
        let calendars = store.calendars(for: .event)
        guard !calendars.isEmpty else { return .unavailable }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
        let events = store.events(matching: predicate).compactMap { item -> Event? in
            guard item.status != .canceled, let from = item.startDate, let until = item.endDate,
                  item.attendees?.contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }) != true
            else { return nil }
            return Event(start: from, end: until, allDay: item.isAllDay, busy: item.availability != .free,
                         title: minutes == nil ? item.title : nil)
        }
        return .answer(schedule(events, start: start, end: end, minutes: minutes, local: true))
    }

    static func schedule(_ events: [Event], start: Date, end: Date, minutes: Int?, zone: TimeZone = .current, local: Bool = false) -> String {
        let suffix = local ? "" : " (\(zone.identifier))"
        let ordered = events.filter { $0.start < end && $0.end > start }.sorted { $0.start < $1.start }
        let dates = Dates(zone: zone, local: local)
        guard let minutes else {
            let rows = ordered.prefix(8).map { "\(dates.range($0.start, $0.end, allDay: $0.allDay)) · \(label($0.title))" }
            if rows.isEmpty {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = zone
                let day = calendar.dateInterval(of: .day, for: start)
                let period = day?.start == start && day?.end == end ? dates.dayLabel(start) : dates.range(start, end)
                return "No events for \(period)\(suffix)."
            }
            return ((local ? [] : [zone.identifier]) + rows + (ordered.count > 8 ? ["More events follow."] : [])).joined(separator: "\n")
        }

        // Only disclose one usable interval. Round the start up so the
        // displayed minute never falls inside a busy event.
        func nextMinute(_ date: Date) -> Date {
            Date(timeIntervalSince1970: ceil(date.timeIntervalSince1970 / 60) * 60)
        }
        let duration = Double(minutes) * 60
        var cursor = nextMinute(start)
        for event in ordered where event.busy && event.end > event.start {
            if event.start.timeIntervalSince(cursor) >= duration { break }
            cursor = max(cursor, nextMinute(event.end))
        }
        if end.timeIntervalSince(cursor) >= duration {
            return "You’re free \(dates.range(cursor, cursor.addingTimeInterval(duration)))\(suffix)."
        }
        return "No \(minutes)-minute opening for \(dates.range(start, end))\(suffix)."
    }

    private struct Dates {
        let day = DateFormatter()
        let shortDay = DateFormatter()
        let local: Bool
        let time = DateFormatter()
        let zone: TimeZone

        init(zone: TimeZone, local: Bool) {
            self.zone = zone
            self.local = local
            for formatter in [day, shortDay, time] {
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = zone
            }
            day.dateFormat = "EEE, MMM d, yyyy"
            shortDay.dateFormat = "EEE, MMM d"
            time.dateFormat = "h:mm a"
        }

        func dayLabel(_ date: Date) -> String {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let useShort = local && calendar.isDate(date, equalTo: .now, toGranularity: .year)
            return (useShort ? shortDay : day).string(from: date)
        }

        func range(_ start: Date, _ end: Date, allDay: Bool = false) -> String {
            let first = dayLabel(start)
            let last = dayLabel(allDay ? max(start, end.addingTimeInterval(-1)) : end)
            if allDay { return (first == last ? first : "\(first)–\(last)") + " · All day" }
            let shift = zone.secondsFromGMT(for: start) != zone.secondsFromGMT(for: end)
            func clock(_ date: Date) -> String {
                time.string(from: date) + (shift ? " \(zone.abbreviation(for: date) ?? "")" : "")
            }
            return "\(first) · \(clock(start))–" + (first == last ? "" : "\(last) · ") + clock(end)
        }
    }

    // MARK: Contacts

    private static func contact(_ name: String, field: DeviceContactField) -> DeviceOutcome {
        let access = permission(CNContactStore.authorizationStatus(for: .contacts))
        guard safe(name), access == .allowed || access == .limited else { return .unavailable }
        let key = field == .email ? CNContactEmailAddressesKey : CNContactPhoneNumbersKey
        let request = CNContactFetchRequest(keysToFetch: [
            CNContactGivenNameKey, CNContactMiddleNameKey, CNContactFamilyNameKey, CNContactNicknameKey, key
        ] as [CNKeyDescriptor])
        request.predicate = CNContact.predicateForContacts(matchingName: name)
        var matches: [CNContact] = []
        do {
            try CNContactStore().enumerateContacts(with: request) { contact, stop in
                if matchesName(contact, name: name) { matches.append(contact) }
                if matches.count > 1 || Task.isCancelled { stop.pointee = true }
            }
        } catch { return .unavailable }
        return detail(matches, field: field)
    }

    // The system name predicate also finds partial matches. A prefix alone
    // must never disclose the details of a different person.
    static func matchesName(_ contact: CNContact, name: String) -> Bool {
        let parts = [contact.givenName, contact.middleName, contact.familyName]
        let full = parts.filter { !$0.isEmpty }.joined(separator: " ")
        let short = [contact.givenName, contact.familyName].joined(separator: " ")
        return [contact.givenName, contact.familyName, contact.nickname, full, short].contains {
            !$0.isEmpty && $0.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    static func detail(_ matches: [CNContact], field: DeviceContactField) -> DeviceOutcome {
        guard let person = matches.first else { return .missing }
        guard matches.count == 1 else { return .ambiguous }
        let values: [String]
        switch field {
        case .email: values = person.emailAddresses.map { $0.value as String }
        case .phone: values = person.phoneNumbers.map { $0.value.stringValue }
        }
        guard let value = values.first else { return .missing }
        guard values.count == 1 else { return .ambiguous }
        guard safe(value) else { return .unavailable }
        switch field {
        case .email:
            guard value.utf8.count <= 254, value.wholeMatch(of: /[\p{L}\p{N}._%+'-]+@[\p{L}\p{N}.-]+/) != nil else { return .unavailable }
        case .phone:
            guard value.utf8.count <= 64, value.contains(where: \.isNumber),
                  value.wholeMatch(of: /[+0-9 ().-]+/) != nil else { return .unavailable }
        }
        return .answer(value)
    }

    // MARK: Reminders

    enum ListChoice: Equatable {
        case all, systemDefault, named(Int), missing, ambiguous
    }

    static func choose(_ name: String?, titles: [String], writing: Bool) -> ListChoice {
        guard let name else { return writing ? .systemDefault : .all }
        guard safe(name) else { return .missing }
        let matches = titles.indices.filter { titles[$0].caseInsensitiveCompare(name) == .orderedSame }
        guard let index = matches.first else { return .missing }
        return matches.count == 1 ? .named(index) : .ambiguous
    }

    private static func reminders(in name: String?, adding title: String?,
                                  valid: @escaping @MainActor () -> Bool) async -> DeviceOutcome {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return .unavailable }
        let store = EKEventStore()
        let lists = name == nil ? [] : store.calendars(for: .reminder)
        let selected: EKCalendar?
        switch choose(name, titles: lists.map(\.title), writing: title != nil) {
        case .missing: return .missing
        case .ambiguous: return .ambiguous
        case .all: selected = nil
        case .systemDefault: selected = store.defaultCalendarForNewReminders()
        case .named(let index): selected = lists[index]
        }

        guard let title else {
            let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil,
                                                                   calendars: selected.map { [$0] })
            return await withCheckedContinuation { continuation in
                _ = store.fetchReminders(matching: predicate) { items in
                    defer { withExtendedLifetime(store) {} }
                    guard let items else { return continuation.resume(returning: .unavailable) }
                    let rows = items.lazy.filter { !$0.isCompleted }.map { Reminder(title: $0.title, due: $0.dueDateComponents) }
                    continuation.resume(returning: .answer(openReminders(Array(rows), local: true)))
                }
            }
        }

        guard let selected else { return .missing }
        guard selected.allowsContentModifications, safe(title) else { return .unchanged }
        let item = EKReminder(eventStore: store)
        item.calendar = selected
        item.title = title
        let listID = selected.calendarIdentifier
        guard await valid(), !Task.isCancelled,
              EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return .unchanged }
        do { try store.save(item, commit: true) }
        catch { return .uncertain }

        guard item.calendar?.calendarIdentifier == listID, item.title == title,
              let token = Stamp(item)?.token else { return .uncertain }
        return .added(list: label(selected.title), token: token)
    }

    struct Reminder {
        let title: String?
        let due: DateComponents?
    }

    static func openReminders(_ reminders: [Reminder], zone: TimeZone = .current, local: Bool = false) -> String {
        guard !reminders.isEmpty else { return "No open reminders." }
        let dates = Dates(zone: zone, local: local)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        // A date without a clock is due on that calendar day wherever the
        // person is. Timed reminders are converted to the displayed zone.
        func dueDate(_ reminder: Reminder) -> Date? {
            guard var parts = reminder.due else { return nil }
            if parts.hour == nil { parts.timeZone = zone }
            return calendar.date(from: parts)
        }
        let ordered = reminders.map { ($0, dueDate($0)) }
            .sorted { ($0.1 ?? .distantFuture) < ($1.1 ?? .distantFuture) }
        var lines = ordered.prefix(8).map { reminder, due in
            let title = label(reminder.title)
            guard let due else { return "• \(title)" }
            let time = reminder.due?.hour == nil ? "" : " at " + dates.time.string(from: due)
            return "• \(title) · \(dates.dayLabel(due))\(time)"
        }
        if ordered.count > 8 { lines.append("More reminders follow.") }
        if !local, ordered.first?.1 != nil { lines.insert(zone.identifier, at: 0) }
        return lines.joined(separator: "\n")
    }

    /// Undo only covers the plain, untimed reminder we created. A fresh
    /// lookup must still have that shape and the same identity and revision.
    struct Stamp {
        var id: String
        var list: String
        var title: String
        var created: Date?
        var modified: Date?
        var completed: Bool
        var hasExtras: Bool
        var timeZone: String?

        var token: String? {
            guard !completed, !hasExtras, !id.isEmpty, !list.isEmpty, !title.isEmpty,
                  let created, let modified else { return nil }
            let fields = [id, list, title, timeZone ?? "", String(created.timeIntervalSinceReferenceDate.bitPattern),
                          String(modified.timeIntervalSinceReferenceDate.bitPattern)]
            guard let data = try? JSONEncoder().encode(fields) else { return nil }
            let digest = Data(SHA256.hash(data: data))
            return Data(id.utf8).base64EncodedString() + "." + digest.base64EncodedString()
        }

        static func identifier(_ token: String) -> String? {
            guard token.utf8.count <= 2048 else { return nil }
            let parts = token.components(separatedBy: ".")
            guard parts.count == 2, let bytes = Data(base64Encoded: parts[0]), !bytes.isEmpty,
                  Data(base64Encoded: parts[1])?.count == SHA256.byteCount else { return nil }
            return String(data: bytes, encoding: .utf8)
        }
    }

    @concurrent
    static func undo(_ token: String, valid: @escaping @MainActor () -> Bool) async -> Bool {
        guard let id = Stamp.identifier(token),
              EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return false }
        let store = EKEventStore()
        guard let item = store.calendarItem(withIdentifier: id) as? EKReminder, item.refresh(),
              item.calendar?.allowsContentModifications == true, Stamp(item)?.token == token,
              await valid(), !Task.isCancelled,
              EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return false }
        do {
            try store.remove(item, commit: true)
            return true
        } catch { return false }
    }
}

private extension AppleDeviceData.Stamp {
    init?(_ item: EKReminder) {
        guard let list = item.calendar, let title = item.title else { return nil }
        self.init(id: item.calendarItemIdentifier, list: list.calendarIdentifier, title: title,
                  created: item.creationDate, modified: item.lastModifiedDate,
                  completed: item.isCompleted || item.completionDate != nil,
                  hasExtras: item.startDateComponents != nil || item.dueDateComponents != nil ||
                      item.priority != 0 || item.hasAlarms || item.hasRecurrenceRules || item.hasAttendees ||
                      item.hasNotes || item.location != nil || item.url != nil,
                  timeZone: item.timeZone?.identifier)
    }
}
