import Contacts
import CoreLocation
import EventKit
import Foundation
import HermesBotCore
import HermesKit
import MapKit

/// Native iPhone/iPad executor for `hermie_phone` tool calls.
/// Enforces the user's per-source Hermie connection choices and OS permissions locally.
@MainActor
enum PhoneToolEngine {
    nonisolated static let maxOutputBytes = 60_000

    static func handle(
        _ request: PhoneToolRequest,
        sources: DeviceConnections,
        phone: PhoneFeatures,
        valid: @escaping @MainActor @Sendable () -> Bool = { true }
    ) async -> String? {
        guard !sources.isSample, !Task.isCancelled, valid() else { return nil }
        sources.refreshPermissions()
        switch request.source.lowercased() {
        case "status":
            return statusJSON(sources: sources, phone: phone)
        case "calendar":
            guard sources.access(.calendar) == .connected else {
                return "Calendar isn't connected on this \(Device.name). Enable it in Settings → This \(Device.name)."
            }
            return await calendar(request, stillAuthorized: sourceCheck(.calendar, sources: sources, valid: valid))
        case "reminders":
            guard sources.access(.reminders) == .connected else {
                return "Reminders isn't connected on this \(Device.name). Enable it in Settings → This \(Device.name)."
            }
            return await reminders(request, stillAuthorized: sourceCheck(.reminders, sources: sources, valid: valid))
        case "contacts":
            guard sources.access(.contacts) == .connected else {
                return "Contacts isn't connected on this \(Device.name). Enable it in Settings → This \(Device.name)."
            }
            return await contacts(request, stillAuthorized: sourceCheck(.contacts, sources: sources, valid: valid))
        case "health":
            guard phone.health.enabled else {
                return "Health isn't connected on this \(Device.name). Enable it in Settings → Health."
            }
            return await health(request, center: phone.health, valid: valid)
        case "location":
            guard phone.outings.locationEnabled else {
                return "Location isn't connected on this \(Device.name). Enable it in Settings → This \(Device.name)."
            }
            return await location(outings: phone.outings, valid: valid)
        case "places":
            return await places(request, sources: sources, phone: phone, valid: valid)
        default:
            return "Unsupported phone source: \(request.source)"
        }
    }

    private static func sourceCheck(
        _ source: DeviceConnections.Source,
        sources: DeviceConnections,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) -> @Sendable () async -> Bool {
        let rev = sources.revision(source)
        return {
            await MainActor.run {
                !Task.isCancelled && valid() && sources.access(source) == .connected && sources.revision(source) == rev
            }
        }
    }

    // MARK: - Status

    static func statusJSON(sources: DeviceConnections, phone: PhoneFeatures) -> String {
        let payload: [String: Any] = [
            "device": Device.name,
            "timezone": TimeZone.current.identifier,
            "sources": [
                "calendar": sources.access(.calendar).rawValue,
                "reminders": sources.access(.reminders).rawValue,
                "contacts": sources.access(.contacts).rawValue,
                "health": phone.health.enabled ? "connected" : "available",
                "location": phone.outings.locationDenied ? "denied" : (phone.outings.locationEnabled ? "connected" : "available"),
                "places": "available",
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"device":"iPhone"}"#
        }
        return text
    }

    // MARK: - Calendar

    private static func calendar(
        _ request: PhoneToolRequest,
        stillAuthorized: @escaping @Sendable () async -> Bool
    ) async -> String? {
        if request.action == "create" {
            return await createEvent(request.payload, stillAuthorized: stillAuthorized)
        }
        let now = Date.now
        let window = parseRange(start: request.start, end: request.end, defaultStart: Calendar.current.startOfDay(for: now), defaultDays: 7)
        guard let (start, end) = window else {
            return "Invalid date range. Provide ISO 8601 start/end with start before end (max 366 days)."
        }
        let limit = clampLimit(request.limit, defaultValue: 50, max: 200)
        let query = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filter = request.filter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return await Task.detached(priority: .userInitiated) { () -> String? in
            guard await stillAuthorized() else { return nil }
            guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
                return "Calendar access is not granted in iOS Settings."
            }
            let store = EKEventStore()
            var calendars = store.calendars(for: .event)
            if !filter.isEmpty {
                calendars = calendars.filter { $0.title.localizedCaseInsensitiveContains(filter) }
                if calendars.isEmpty {
                    return "No calendar matching \"\(filter)\"."
                }
            }
            guard !calendars.isEmpty else { return "No calendars available." }
            let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
            let raw = store.events(matching: predicate).filter { item in
                guard item.status != .canceled,
                      item.attendees?.contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }) != true
                else { return false }
                guard !query.isEmpty else { return true }
                let hay = [item.title, item.location, item.notes, item.calendar?.title].compactMap { $0 }.joined(separator: " ")
                return hay.localizedCaseInsensitiveContains(query)
            }.sorted { $0.startDate < $1.startDate }

            let events = raw.map {
                CalendarItem(
                    start: $0.startDate,
                    end: $0.endDate,
                    allDay: $0.isAllDay,
                    title: $0.title ?? "Untitled",
                    calendar: $0.calendar?.title ?? "",
                    location: $0.location,
                    notes: $0.notes
                )
            }
            guard await stillAuthorized() else { return nil }
            return formatCalendar(events, start: start, end: end, limit: limit)
        }.value
    }

    struct CalendarItem: Sendable {
        let start: Date
        let end: Date
        let allDay: Bool
        let title: String
        let calendar: String
        let location: String?
        let notes: String?
    }

    nonisolated static func formatCalendar(_ events: [CalendarItem], start: Date, end: Date, limit: Int, timeZone: TimeZone = .current) -> String {
        let headerFmt = ISO8601DateFormatter()
        headerFmt.timeZone = timeZone
        headerFmt.formatOptions = [.withFullDate]
        let rangeLabel = "\(headerFmt.string(from: start)) to \(headerFmt.string(from: end)) (\(timeZone.identifier))"
        guard !events.isEmpty else {
            return "No calendar events for \(rangeLabel)."
        }
        let shown = Array(events.prefix(limit))
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = timeZone
        df.dateFormat = "EEE, MMM d, yyyy"
        let tf = DateFormatter()
        tf.locale = Locale(identifier: "en_US_POSIX")
        tf.timeZone = timeZone
        tf.dateFormat = "h:mm a"

        var header = "Calendar events (\(rangeLabel)) — \(shown.count)"
        if events.count > shown.count { header += " of \(events.count)" }
        var lines = [header]
        for event in shown {
            let day = df.string(from: event.start)
            let when: String
            if event.allDay {
                when = "\(day) · All day"
            } else {
                let endDay = df.string(from: event.end)
                let endLabel = endDay == day ? tf.string(from: event.end) : "\(endDay) \(tf.string(from: event.end))"
                when = "\(day) · \(tf.string(from: event.start))–\(endLabel)"
            }
            var row = "- \(when) | \(cleanLine(event.title))"
            if !event.calendar.isEmpty { row += " [\(cleanLine(event.calendar))]" }
            if let loc = event.location?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
                row += "\n  Location: \(cleanLine(loc))"
            }
            if let notes = event.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                row += "\n  Notes: \(cleanLine(String(notes.prefix(300))))"
            }
            lines.append(row)
        }
        return joinBounded(lines)
    }

    private static func createEvent(
        _ payload: JSONValue?,
        stillAuthorized: @escaping @Sendable () async -> Bool
    ) async -> String? {
        guard case .object(let map)? = payload,
              let title = map["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
              let startRaw = map["start"]?.stringValue,
              let startDate = parseISO8601(startRaw) else {
            return "Invalid calendar create payload. Requires title and ISO 8601 start."
        }
        let allDay = map["all_day"]?.boolValue ?? false
        let endDate: Date
        if let endRaw = map["end"]?.stringValue, let parsed = parseISO8601(endRaw) {
            endDate = parsed
        } else {
            let minutes = map["minutes"]?.intValue ?? (allDay ? 1440 : 60)
            guard (1...(7 * 1440)).contains(minutes) else { return "Invalid event duration." }
            endDate = startDate.addingTimeInterval(Double(minutes) * 60)
        }
        guard endDate >= startDate else { return "Event end must be after start." }
        let calendarName = map["calendar"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let location = map["location"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = map["notes"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        return await Task.detached(priority: .userInitiated) { () -> String? in
            guard await stillAuthorized() else { return nil }
            guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
                return "Calendar access is not granted in iOS Settings."
            }
            let store = EKEventStore()
            let targetCalendar: EKCalendar?
            if let calendarName, !calendarName.isEmpty {
                targetCalendar = store.calendars(for: .event).first { $0.title.caseInsensitiveCompare(calendarName) == .orderedSame }
                    ?? store.calendars(for: .event).first { $0.title.localizedCaseInsensitiveContains(calendarName) }
                guard targetCalendar != nil else { return "No calendar named \"\(calendarName)\"." }
            } else {
                targetCalendar = store.defaultCalendarForNewEvents
            }
            guard let targetCalendar, targetCalendar.allowsContentModifications else {
                return "Selected calendar does not allow adding events."
            }
            let event = EKEvent(eventStore: store)
            event.calendar = targetCalendar
            event.title = title
            event.startDate = startDate
            event.endDate = endDate
            event.isAllDay = allDay
            if let location, !location.isEmpty { event.location = location }
            if let notes, !notes.isEmpty { event.notes = notes }
            guard await stillAuthorized() else { return nil }
            do {
                try store.save(event, span: .thisEvent, commit: true)
                return "Created calendar event \"\(cleanLine(title))\" in \(cleanLine(targetCalendar.title))."
            } catch {
                return "Failed to save calendar event."
            }
        }.value
    }

    // MARK: - Reminders

    private static func reminders(
        _ request: PhoneToolRequest,
        stillAuthorized: @escaping @Sendable () async -> Bool
    ) async -> String? {
        if request.action == "create" {
            return await createReminder(request.payload, stillAuthorized: stillAuthorized)
        }
        if request.action == "complete" {
            return await completeReminder(request.payload, stillAuthorized: stillAuthorized)
        }
        let limit = clampLimit(request.limit, defaultValue: 50, max: 200)
        let query = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawFilter = request.filter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let startBound = request.start.flatMap { parseISO8601($0) }
        let endBound = request.end.flatMap { parseISO8601($0, endOfDay: true) }
        return await Task.detached(priority: .userInitiated) { () -> String? in
            guard await stillAuthorized() else { return nil }
            guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
                return "Reminders access is not granted in iOS Settings."
            }
            let store = EKEventStore()
            let stateMode: String
            let listFilter: String
            switch rawFilter.lowercased() {
            case "", "open", "incomplete":
                stateMode = "open"
                listFilter = ""
            case "completed", "done":
                stateMode = "completed"
                listFilter = ""
            case "all":
                stateMode = "all"
                listFilter = ""
            default:
                stateMode = "open"
                listFilter = rawFilter
            }
            var lists = store.calendars(for: .reminder)
            if !listFilter.isEmpty {
                lists = lists.filter { $0.title.localizedCaseInsensitiveContains(listFilter) }
                if lists.isEmpty { return "No reminder list matching \"\(listFilter)\"." }
            }
            let predicate: NSPredicate
            switch stateMode {
            case "completed":
                predicate = store.predicateForCompletedReminders(withCompletionDateStarting: startBound, ending: endBound, calendars: lists.isEmpty ? nil : lists)
            case "all":
                predicate = store.predicateForReminders(in: lists.isEmpty ? nil : lists)
            default:
                predicate = store.predicateForIncompleteReminders(withDueDateStarting: startBound, ending: endBound, calendars: lists.isEmpty ? nil : lists)
            }
            let fetched: [ReminderItem]? = await withCheckedContinuation { cont in
                _ = store.fetchReminders(matching: predicate) { items in
                    defer { withExtendedLifetime(store) {} }
                    guard let items else { return cont.resume(returning: nil) }
                    let mapped = items.compactMap { item -> ReminderItem? in
                        if stateMode == "open", item.isCompleted { return nil }
                        if !query.isEmpty {
                            let hay = [item.title, item.notes, item.calendar?.title].compactMap { $0 }.joined(separator: " ")
                            if !hay.localizedCaseInsensitiveContains(query) { return nil }
                        }
                        let due = item.dueDateComponents.flatMap { Calendar.current.date(from: $0) }
                        if stateMode == "all" {
                            if let startBound, let due, due < startBound { return nil }
                            if let endBound, let due, due > endBound { return nil }
                        }
                        return ReminderItem(
                            id: item.calendarItemIdentifier,
                            title: item.title ?? "Untitled",
                            list: item.calendar?.title ?? "",
                            due: due,
                            completed: item.isCompleted,
                            notes: item.notes
                        )
                    }
                    cont.resume(returning: mapped)
                }
            }
            guard await stillAuthorized() else { return nil }
            guard let fetched else { return "Could not read reminders." }
            return formatReminders(fetched, limit: limit)
        }.value
    }

    struct ReminderItem: Sendable {
        let id: String
        let title: String
        let list: String
        let due: Date?
        let completed: Bool
        let notes: String?
    }

    nonisolated static func formatReminders(_ items: [ReminderItem], limit: Int, timeZone: TimeZone = .current) -> String {
        guard !items.isEmpty else { return "No matching reminders." }
        let sorted = items.sorted { lhs, rhs in
            if lhs.completed != rhs.completed { return !lhs.completed }
            return (lhs.due ?? .distantFuture) < (rhs.due ?? .distantFuture)
        }
        let shown = Array(sorted.prefix(limit))
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = timeZone
        df.dateFormat = "yyyy-MM-dd HH:mm"

        var header = "Reminders — \(shown.count)"
        if sorted.count > shown.count { header += " of \(sorted.count)" }
        var lines = [header]
        for item in shown {
            let box = item.completed ? "[x]" : "[ ]"
            var row = "- \(box) \(cleanLine(item.title))"
            if !item.list.isEmpty { row += " [\(cleanLine(item.list))]" }
            if let due = item.due { row += " · Due: \(df.string(from: due))" }
            row += " (id: \(item.id))"
            if let notes = item.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                row += "\n  Notes: \(cleanLine(String(notes.prefix(300))))"
            }
            lines.append(row)
        }
        return joinBounded(lines)
    }

    private static func createReminder(
        _ payload: JSONValue?,
        stillAuthorized: @escaping @Sendable () async -> Bool
    ) async -> String? {
        guard case .object(let map)? = payload,
              let title = map["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return "Invalid reminders create payload. Requires title."
        }
        let listName = map["list"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = map["notes"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let dueDate = map["due"]?.stringValue.flatMap { parseISO8601($0) }
        return await Task.detached(priority: .userInitiated) { () -> String? in
            guard await stillAuthorized() else { return nil }
            guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
                return "Reminders access is not granted in iOS Settings."
            }
            let store = EKEventStore()
            let targetList: EKCalendar?
            if let listName, !listName.isEmpty {
                targetList = store.calendars(for: .reminder).first { $0.title.caseInsensitiveCompare(listName) == .orderedSame }
                    ?? store.calendars(for: .reminder).first { $0.title.localizedCaseInsensitiveContains(listName) }
                guard targetList != nil else { return "No reminder list named \"\(listName)\"." }
            } else {
                targetList = store.defaultCalendarForNewReminders()
            }
            guard let targetList, targetList.allowsContentModifications else {
                return "Selected reminder list does not allow adding reminders."
            }
            let item = EKReminder(eventStore: store)
            item.calendar = targetList
            item.title = title
            if let notes, !notes.isEmpty { item.notes = notes }
            if let dueDate {
                item.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: dueDate)
            }
            guard await stillAuthorized() else { return nil }
            do {
                try store.save(item, commit: true)
                return "Added reminder \"\(cleanLine(title))\" to \(cleanLine(targetList.title)) (id: \(item.calendarItemIdentifier))."
            } catch {
                return "Failed to save reminder."
            }
        }.value
    }

    private enum ReminderMatch: Sendable {
        case none, ambiguous, found(id: String, title: String)
    }

    private static func completeReminder(
        _ payload: JSONValue?,
        stillAuthorized: @escaping @Sendable () async -> Bool
    ) async -> String? {
        guard case .object(let map)? = payload else {
            return "Invalid reminders complete payload. Requires id or title."
        }
        let id = map["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = map["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !id.isEmpty || !title.isEmpty else {
            return "Invalid reminders complete payload. Requires id or title."
        }
        return await Task.detached(priority: .userInitiated) { () -> String? in
            guard await stillAuthorized() else { return nil }
            guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
                return "Reminders access is not granted in iOS Settings."
            }
            let store = EKEventStore()
            let targetID: String
            let targetLabel: String
            if !id.isEmpty {
                targetID = id
                targetLabel = id
            } else {
                let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
                let match: ReminderMatch = await withCheckedContinuation { cont in
                    _ = store.fetchReminders(matching: predicate) { items in
                        defer { withExtendedLifetime(store) {} }
                        let open = (items ?? []).filter { !$0.isCompleted && ($0.title ?? "").caseInsensitiveCompare(title) == .orderedSame }
                        guard let first = open.first else { return cont.resume(returning: .none) }
                        if open.count > 1 { return cont.resume(returning: .ambiguous) }
                        cont.resume(returning: .found(id: first.calendarItemIdentifier, title: first.title ?? title))
                    }
                }
                guard await stillAuthorized() else { return nil }
                switch match {
                case .none:
                    return "No open reminder matching \"\(cleanLine(title))\"."
                case .ambiguous:
                    return "Multiple open reminders match \"\(cleanLine(title))\". Pass the exact id to complete one."
                case .found(let foundID, let foundTitle):
                    targetID = foundID
                    targetLabel = foundTitle
                }
            }
            guard await stillAuthorized() else { return nil }
            guard let item = store.calendarItem(withIdentifier: targetID) as? EKReminder else {
                return id.isEmpty
                    ? "No open reminder matching \"\(cleanLine(title))\"."
                    : "No reminder found with id \(id)."
            }
            guard !item.isCompleted else { return "Reminder \"\(cleanLine(item.title ?? targetLabel))\" is already completed." }
            item.isCompleted = true
            do {
                try store.save(item, commit: true)
                return "Completed reminder \"\(cleanLine(item.title ?? targetLabel))\"."
            } catch {
                return "Failed to complete reminder."
            }
        }.value
    }

    // MARK: - Contacts

    struct ContactItem: Sendable {
        let name: String
        let nickname: String
        let organization: String
        let jobTitle: String
        let phones: [(label: String, value: String)]
        let emails: [(label: String, value: String)]
        let birthday: String?
    }

    private static func contacts(
        _ request: PhoneToolRequest,
        stillAuthorized: @escaping @Sendable () async -> Bool
    ) async -> String? {
        let query = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = clampLimit(request.limit, defaultValue: 50, max: 200)
        return await Task.detached(priority: .userInitiated) { () -> String? in
            guard await stillAuthorized() else { return nil }
            let status = CNContactStore.authorizationStatus(for: .contacts)
            guard status == .authorized || status == .limited else {
                return "Contacts access is not granted in iOS Settings."
            }
            let keys: [CNKeyDescriptor] = [
                CNContactGivenNameKey as CNKeyDescriptor,
                CNContactMiddleNameKey as CNKeyDescriptor,
                CNContactFamilyNameKey as CNKeyDescriptor,
                CNContactNicknameKey as CNKeyDescriptor,
                CNContactOrganizationNameKey as CNKeyDescriptor,
                CNContactJobTitleKey as CNKeyDescriptor,
                CNContactPhoneNumbersKey as CNKeyDescriptor,
                CNContactEmailAddressesKey as CNKeyDescriptor,
                CNContactBirthdayKey as CNKeyDescriptor,
            ]
            let fetch = CNContactFetchRequest(keysToFetch: keys)
            fetch.sortOrder = .givenName
            var items: [ContactItem] = []
            do {
                try CNContactStore().enumerateContacts(with: fetch) { contact, stop in
                    if Task.isCancelled { stop.pointee = true; return }
                    let full = [contact.givenName, contact.middleName, contact.familyName]
                        .filter { !$0.isEmpty }.joined(separator: " ")
                    let name = full.isEmpty ? (contact.organizationName.isEmpty ? contact.nickname : contact.organizationName) : full
                    let phones = contact.phoneNumbers.map { item -> (String, String) in
                        let lbl = item.label.map { CNLabeledValue<NSString>.localizedString(forLabel: $0) } ?? ""
                        return (lbl, item.value.stringValue)
                    }
                    let emails = contact.emailAddresses.map { item -> (String, String) in
                        let lbl = item.label.map { CNLabeledValue<NSString>.localizedString(forLabel: $0) } ?? ""
                        return (lbl, item.value as String)
                    }
                    if !query.isEmpty {
                        let hay = ([name, contact.nickname, contact.organizationName, contact.jobTitle]
                            + phones.map(\.1) + emails.map(\.1)).joined(separator: " ")
                        guard hay.localizedCaseInsensitiveContains(query) else { return }
                    }
                    let bday = contact.birthday.flatMap { comps -> String? in
                        guard let m = comps.month, let d = comps.day else { return nil }
                        if let y = comps.year { return String(format: "%04d-%02d-%02d", y, m, d) }
                        return String(format: "%02d-%02d", m, d)
                    }
                    items.append(ContactItem(
                        name: name.isEmpty ? "Unnamed contact" : name,
                        nickname: contact.nickname,
                        organization: contact.organizationName,
                        jobTitle: contact.jobTitle,
                        phones: phones,
                        emails: emails,
                        birthday: bday
                    ))
                    if items.count >= 500 { stop.pointee = true }
                }
            } catch {
                return "Could not read contacts."
            }
            guard await stillAuthorized() else { return nil }
            return formatContacts(items, query: query, limit: limit)
        }.value
    }

    nonisolated static func formatContacts(_ items: [ContactItem], query: String, limit: Int) -> String {
        guard !items.isEmpty else {
            return query.isEmpty ? "No contacts found." : "No contacts matching \"\(cleanLine(query))\"."
        }
        let shown = Array(items.prefix(limit))
        var header = query.isEmpty ? "Contacts — \(shown.count)" : "Contacts matching \"\(cleanLine(query))\" — \(shown.count)"
        if items.count > shown.count { header += " of \(items.count)" }
        var lines = [header]
        for person in shown {
            var title = cleanLine(person.name)
            if !person.nickname.isEmpty { title += " (\(cleanLine(person.nickname)))" }
            if !person.organization.isEmpty {
                let role = person.jobTitle.isEmpty ? person.organization : "\(person.jobTitle), \(person.organization)"
                title += " — \(cleanLine(role))"
            }
            var parts = ["- \(title)"]
            if !person.phones.isEmpty {
                let joined = person.phones.map { p in
                    p.label.isEmpty ? cleanLine(p.value) : "\(cleanLine(p.label)): \(cleanLine(p.value))"
                }.joined(separator: ", ")
                parts.append("  Phone: \(joined)")
            }
            if !person.emails.isEmpty {
                let joined = person.emails.map { e in
                    e.label.isEmpty ? cleanLine(e.value) : "\(cleanLine(e.label)): \(cleanLine(e.value))"
                }.joined(separator: ", ")
                parts.append("  Email: \(joined)")
            }
            if let bday = person.birthday { parts.append("  Birthday: \(bday)") }
            lines.append(parts.joined(separator: "\n"))
        }
        return joinBounded(lines)
    }

    // MARK: - Health

    private static func health(
        _ request: PhoneToolRequest,
        center: WellnessCenter,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> String? {
        if request.action == "log" {
            return await logHealth(request.payload, center: center, valid: valid)
        }
        let now = Date.now
        let defaultStart = Calendar.current.date(byAdding: .day, value: -14, to: Calendar.current.startOfDay(for: now)) ?? now
        guard let (start, end) = parseRange(start: request.start, end: request.end, defaultStart: defaultStart, defaultDays: 14, defaultEnd: now) else {
            return "Invalid Health date range. Provide ISO 8601 start/end (max 366 days)."
        }
        let requested = selectHealthMetrics(query: request.query, filter: request.filter, available: center.access.reads)
        guard !requested.isEmpty else {
            return "No matching Health metrics are connected. Connected metrics: \(center.access.reads.map(\.rawValue).sorted().joined(separator: ", "))."
        }
        guard let store = WellnessStore() else {
            return "Health data is not available on this \(Device.name)."
        }
        let window = WellnessWindow(start: start, end: min(end, now))
        do {
            let report = try await store.read(requested, window: window) { !Task.isCancelled && valid() && center.enabled }
            guard !Task.isCancelled, valid(), center.enabled else { return nil }
            return formatHealthReport(report, start: start, end: min(end, now))
        } catch is CancellationError {
            return nil
        } catch {
            return "Couldn't read Health data. Make sure the device is unlocked and Health access is enabled."
        }
    }

    private static func logHealth(
        _ payload: JSONValue?,
        center: WellnessCenter,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> String? {
        guard case .object(let map)? = payload else {
            return "Invalid health log payload. Provide nutrition fields: water (mL), calories (kcal), protein/carbs/fat/fiber (g)."
        }
        var amounts: [WellnessMetric: Double] = [:]
        for metric in WellnessMetric.nutrition {
            if let value = map[metric.rawValue]?.numberValue, value.isFinite, value > 0 {
                let cap: Double = (metric == .water || metric == .calories) ? 10_000 : 1_000
                guard value <= cap else { return "Value for \(metric.rawValue) exceeds allowed range." }
                amounts[metric] = value
            }
        }
        guard !amounts.isEmpty, let entry = WellnessEntry(amounts: amounts) else {
            return "Invalid health log payload. Provide at least one positive nutrition metric."
        }
        guard Set(amounts.keys).isSubset(of: center.access.writes) else {
            return "Health write access for those nutrition metrics is not enabled in Hermie."
        }
        guard let store = WellnessStore() else {
            return "Health data is not available on this \(Device.name)."
        }
        guard !Task.isCancelled, valid(), center.enabled, Set(amounts.keys).isSubset(of: center.access.writes) else { return nil }
        do {
            _ = try await store.log(entry)
            guard valid() else { return nil }
            return "Logged to Apple Health: \(entry.summary)."
        } catch {
            return "Failed to save nutrition entry to Apple Health."
        }
    }

    nonisolated static func selectHealthMetrics(query: String, filter: String?, available: Set<WellnessMetric>) -> Set<WellnessMetric> {
        let combined = [query, filter ?? ""].joined(separator: " ").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !combined.isEmpty else { return available }
        var picked = Set<WellnessMetric>()
        let tokens: [(String, [WellnessMetric])] = [
            ("sleep", [.sleep]),
            ("workout", [.workouts]),
            ("run", [.runs, .distance]),
            ("pace", [.runs, .distance]),
            ("step", [.steps]),
            ("distance", [.distance]),
            ("active", [.activeEnergy]),
            ("burn", [.activeEnergy]),
            ("exercise", [.exercise]),
            ("resting", [.restingHeart]),
            ("rhr", [.restingHeart]),
            ("hrv", [.variability]),
            ("variability", [.variability]),
            ("heart", [.heart, .restingHeart, .variability]),
            ("water", [.water]),
            ("hydrat", [.water]),
            ("calor", [.calories]),
            ("protein", [.protein]),
            ("carb", [.carbs]),
            ("fat", [.fat]),
            ("fiber", [.fiber]),
            ("macro", [.protein, .carbs, .fat]),
            ("nutrition", Array(WellnessMetric.nutrition)),
            ("recovery", [.sleep, .restingHeart, .variability]),
        ]
        for (needle, metrics) in tokens where combined.contains(needle) {
            picked.formUnion(metrics)
        }
        for metric in WellnessMetric.allCases where combined.contains(metric.rawValue.lowercased()) {
            picked.insert(metric)
        }
        if !picked.isEmpty {
            return picked.intersection(available)
        }
        return available
    }

    nonisolated static func formatHealthReport(_ report: WellnessReport, start: Date, end: Date, timeZone: TimeZone = .current) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = timeZone
        df.dateFormat = "yyyy-MM-dd"
        let header = "Health data (\(df.string(from: start)) to \(df.string(from: end)), \(timeZone.identifier))"
        let available = report.available
        guard !available.isEmpty || !report.runs.isEmpty else {
            return "\(header)\nNo recorded Health samples in that date range."
        }
        var lines = [header]
        if let runSummary = report.runComparison {
            lines.append("Recent runs:\n\(runSummary)")
        }
        for series in available {
            let recorded = zip(series.window.dates, series.values).compactMap { day, val -> (Date, Double)? in
                val.map { (day, $0) }
            }
            guard !recorded.isEmpty else { continue }
            let sum = recorded.reduce(0.0) { $0 + $1.1 }
            let avg = sum / Double(recorded.count)
            let summaryLine = series.metric.totalsWeek
                ? "total \(series.metric.format(sum)) across \(recorded.count) recorded days (avg \(series.metric.format(avg))/day)"
                : "daily avg \(series.metric.format(avg)) across \(recorded.count) recorded days"
            var block = ["## \(series.metric.name) — \(summaryLine)"]
            for (day, val) in recorded {
                block.append("  \(df.string(from: day)): \(series.metric.format(val))")
            }
            lines.append(block.joined(separator: "\n"))
        }
        return joinBounded(lines)
    }

    // MARK: - Location & Places

    private static func location(
        outings: OutingCenter,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> String? {
        guard let fix = await OutingLocation().read(), OutingLocation.usable(fix) else {
            guard !Task.isCancelled, valid(), outings.locationEnabled else { return nil }
            return "Couldn't obtain a recent location fix. Check Location Services in iOS Settings."
        }
        guard !Task.isCancelled, valid(), outings.locationEnabled else { return nil }
        let coords = String(format: "%.5f, %.5f", fix.coordinate.latitude, fix.coordinate.longitude)
        let accuracy = Int(fix.horizontalAccuracy.rounded())
        var placeDesc = ""
        if let req = MKReverseGeocodingRequest(location: fix),
           let items = try? await req.mapItems,
           let first = items.first {
            let parts = [first.address?.shortAddress, first.address?.fullAddress].compactMap { $0 }.filter { !$0.isEmpty }
            if let best = parts.first { placeDesc = "\nAddress: \(cleanLine(best))" }
        }
        guard !Task.isCancelled, valid(), outings.locationEnabled else { return nil }
        return "Current location: \(coords) (±\(accuracy)m)\(placeDesc)"
    }

    private static func places(
        _ request: PhoneToolRequest,
        sources: DeviceConnections,
        phone: PhoneFeatures,
        valid: @escaping @MainActor @Sendable () -> Bool
    ) async -> String? {
        let query = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return "Provide a place query (for example \"sushi\", \"coffee\", or \"pharmacy\")."
        }
        let limit = clampLimit(request.limit, defaultValue: 10, max: 25)
        let filter = request.filter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerFilter = filter.lowercased()

        var anchor: CLLocation?
        var anchorLabel = ""

        if lowerFilter.isEmpty || ["near me", "here", "nearby", "current location"].contains(lowerFilter) {
            if phone.outings.locationEnabled {
                if let fix = await OutingLocation().read(), OutingLocation.usable(fix) {
                    guard !Task.isCancelled, valid(), phone.outings.locationEnabled else { return nil }
                    anchor = fix
                    anchorLabel = "near current location"
                } else {
                    guard !Task.isCancelled, valid() else { return nil }
                    return "Couldn't get a recent location fix. Try specifying a city, neighborhood or address in filter."
                }
            } else {
                return "Location isn't connected on this \(Device.name). Enable it in Settings → This \(Device.name), or pass a city, neighborhood, or address in filter."
            }
        } else if ["next meeting", "meeting"].contains(lowerFilter) {
            guard sources.access(.calendar) == .connected else {
                return "Calendar isn't connected on this \(Device.name) to look up your next meeting's location."
            }
            let calCheck = sourceCheck(.calendar, sources: sources, valid: valid)
            if let coord = await nextMeetingCoordinate() {
                guard await calCheck() else { return nil }
                anchor = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
                anchorLabel = "near next meeting"
            } else {
                guard await calCheck() else { return nil }
                return "Couldn't find a location on your next upcoming calendar event."
            }
        } else {
            // Resolve named place/address anchor via MKLocalSearch.
            let anchorReq = MKLocalSearch.Request()
            anchorReq.naturalLanguageQuery = filter
            if let resp = try? await MKLocalSearch(request: anchorReq).start(),
               let first = resp.mapItems.first(where: { CLLocationCoordinate2DIsValid($0.location.coordinate) }) {
                anchor = first.location
                anchorLabel = "near \(cleanLine(first.name ?? filter))"
            } else {
                anchorLabel = "near \(cleanLine(filter))"
            }
            guard !Task.isCancelled, valid() else { return nil }
        }

        let searchReq = MKLocalSearch.Request()
        searchReq.naturalLanguageQuery = anchor == nil && !filter.isEmpty ? "\(query) \(filter)" : query
        if let anchor {
            searchReq.region = MKCoordinateRegion(center: anchor.coordinate, latitudinalMeters: 8000, longitudinalMeters: 8000)
        }
        do {
            let response = try await MKLocalSearch(request: searchReq).start()
            guard !Task.isCancelled, valid() else { return nil }
            var items = response.mapItems.filter { CLLocationCoordinate2DIsValid($0.location.coordinate) }
            if let anchor {
                items.sort { $0.location.distance(from: anchor) < $1.location.distance(from: anchor) }
            }
            let shown = Array(items.prefix(limit))
            guard !shown.isEmpty else {
                return "No places found for \"\(cleanLine(query))\"\(anchorLabel.isEmpty ? "" : " \(anchorLabel)")."
            }
            var header = "Places for \"\(cleanLine(query))\"\(anchorLabel.isEmpty ? "" : " (\(anchorLabel))") — \(shown.count)"
            if items.count > shown.count { header += " of \(items.count)" }
            var lines = [header]
            for item in shown {
                let name = cleanLine(item.name ?? "Unnamed place")
                let address = cleanLine(item.address?.fullAddress ?? item.address?.shortAddress ?? "")
                var row = "- \(name)"
                if let anchor {
                    let meters = item.location.distance(from: anchor)
                    let dist = meters < 1000 ? "\(Int(meters.rounded())) m" : String(format: "%.1f km", meters / 1000)
                    row += " (\(dist))"
                }
                if !address.isEmpty { row += " — \(address)" }
                if let phone = item.phoneNumber, !phone.isEmpty { row += " · \(cleanLine(phone))" }
                if let url = item.url?.absoluteString, !url.isEmpty { row += " · \(url)" }
                lines.append(row)
            }
            return joinBounded(lines)
        } catch {
            guard !Task.isCancelled, valid() else { return nil }
            return "Couldn't search Apple Maps for \"\(cleanLine(query))\"."
        }
    }

    private static func nextMeetingCoordinate() async -> CLLocationCoordinate2D? {
        await Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled, EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
            let store = EKEventStore()
            let now = Date.now
            let query = store.predicateForEvents(withStart: now, end: now.addingTimeInterval(7 * 86400), calendars: nil)
            let events = store.events(matching: query).filter { event in
                !event.isAllDay && event.startDate >= now && event.status != .canceled && event.availability != .free
                    && event.attendees?.contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }) != true
            }.sorted { $0.startDate < $1.startDate }
            guard let first = events.first,
                  let coord = first.structuredLocation?.geoLocation?.coordinate,
                  CLLocationCoordinate2DIsValid(coord) else { return nil }
            return coord
        }.value
    }

    // MARK: - Formatting & Parsing Helpers

    nonisolated static func clampLimit(_ value: Int?, defaultValue: Int, max: Int) -> Int {
        guard let value else { return defaultValue }
        return Swift.min(Swift.max(value, 1), max)
    }

    nonisolated static func cleanLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func joinBounded(_ lines: [String]) -> String {
        var result = ""
        let suffix = "\n[Output shortened]"
        let budget = max(0, maxOutputBytes - suffix.utf8.count)
        for line in lines {
            let next = result.isEmpty ? line : result + "\n" + line
            if next.utf8.count + suffix.utf8.count > maxOutputBytes {
                if result.isEmpty {
                    var prefix = ""
                    var used = 0
                    for ch in line {
                        let len = ch.utf8.count
                        if used + len > budget { break }
                        prefix.append(ch)
                        used += len
                    }
                    return prefix + suffix
                }
                return result + suffix
            }
            result = next
        }
        return result
    }

    nonisolated static func parseRange(
        start: String?,
        end: String?,
        defaultStart: Date,
        defaultDays: Int,
        defaultEnd: Date? = nil,
        calendar: Calendar = .current
    ) -> (Date, Date)? {
        let startDate: Date
        if let start {
            guard let parsed = parseISO8601(start, calendar: calendar) else { return nil }
            startDate = parsed
        } else {
            startDate = defaultStart
        }
        let endDate: Date
        if let end {
            guard let parsed = parseISO8601(end, endOfDay: true, calendar: calendar) else { return nil }
            endDate = parsed
        } else if let defaultEnd {
            endDate = defaultEnd
        } else {
            endDate = calendar.date(byAdding: .day, value: defaultDays, to: startDate) ?? startDate.addingTimeInterval(Double(defaultDays) * 86400)
        }
        guard endDate >= startDate, endDate.timeIntervalSince(startDate) <= 366 * 86400 else { return nil }
        return (startDate, endDate)
    }

    nonisolated static func parseISO8601(_ raw: String, endOfDay: Bool = false, calendar: Calendar = .current) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Date-only YYYY-MM-DD
        if trimmed.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) != nil {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.timeZone = calendar.timeZone
            df.dateFormat = "yyyy-MM-dd"
            guard let day = df.date(from: trimmed) else { return nil }
            if endOfDay {
                return calendar.date(byAdding: DateComponents(day: 1, second: -1), to: day) ?? day
            }
            return day
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = iso.date(from: trimmed) { return parsed }
        iso.formatOptions = [.withInternetDateTime]
        if let parsed = iso.date(from: trimmed) { return parsed }
        // Local datetime without timezone offset (e.g. 2026-12-15T10:30 or 2026-12-15 10:30:00)
        for fmt in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.timeZone = calendar.timeZone
            df.dateFormat = fmt
            if let parsed = df.date(from: trimmed) { return parsed }
        }
        return nil
    }
}
