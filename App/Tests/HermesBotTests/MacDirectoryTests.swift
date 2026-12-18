import Contacts
import Foundation
import HermesBotCore
import HermesKit
import Testing
@testable import HermesBot

struct MacDirectoryTests {
    @Test func emptySelectionNeverOpensAStore() async throws {
        for kind in [MacDirectory.Kind.contacts, .calendar] {
            #expect(try await MacDirectory.search("day", kind: kind, ids: []).isEmpty)
        }
        let empty = try DirectorySearch("day", ids: [])
        #expect(!empty.allows("day"))
        let results = try empty.contacts { _, _, _ in Issue.record("Unexpected fetch") }
        #expect(results.isEmpty)
    }

    @Test func scopeUsesOnlyTheSavedOpaqueID() throws {
        let item = MacDirectory.Item(id: "A-É", title: "Work")
        let saved = try JSONEncoder().encode(item)
        let restored = try JSONDecoder().decode(MacDirectory.Item.self, from: saved)
        #expect(restored == item)
        let query = try DirectorySearch("Day", ids: [restored.id])
        #expect(query.allows("A-É"))
        for id in ["Work", "a-É", "A-E\u{301}", "A-É ", ""] { #expect(!query.allows(id)) }
        let all = try DirectorySearch("Day", ids: nil)
        #expect(all.allows("another"))
        #expect(!all.allows(nil))
        for invalid in ["", "  ", "a\nb", "day\0", String(repeating: "a", count: 121),
                        String(repeating: "👋🏿", count: 80)] {
            #expect(throws: (any Error).self) { try DirectorySearch(invalid, ids: nil) }
        }
        #expect(throws: (any Error).self) { try DirectorySearch("day", ids: [""]) }
    }

    @Test func upcomingTitlesAreLiteralScopedAndChronological() throws {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let window = try DirectorySearch.window(from: start)
        #expect(Calendar.current.dateComponents([.year], from: start, to: window.upperBound).year == 1)
        func event(_ date: Date, _ title: String, _ id: String = "chosen", allDay: Bool = false) -> DirectorySearch.Event {
            .init(calendarID: id, title: title, start: date, allDay: allDay)
        }
        let events = [
            event(start - 1, "Day [2] earlier"), event(start, "Day [2] secret", "other"),
            event(start, "Day 2"), event(window.upperBound, "Day [2] outside"),
            event(window.upperBound - 1, "Day [2] last"), event(start + 30, "Day [2] third"),
            event(start + 10, "Day [2] second", allDay: true), event(start, "Day [2] first")
        ]
        let query = try DirectorySearch(" DAY [2] ", ids: ["chosen"])
        #expect(query.events(events, during: window) == [
            "\(start.formatted(date: .abbreviated, time: .shortened)) — Day [2] first",
            "\((start + 10).formatted(date: .abbreviated, time: .omitted)) — Day [2] second",
            "\((start + 30).formatted(date: .abbreviated, time: .shortened)) — Day [2] third"
        ])
        #expect(query.events([events[4]], during: window).count == 1)
        let stale = try DirectorySearch("Day", ids: ["deleted"])
        #expect(stale.events(events, during: window).isEmpty)
    }

    private func card(_ name: String, email: String) -> CNMutableContact {
        let contact = CNMutableContact()
        contact.givenName = name
        contact.emailAddresses = [email, "second@example.test"].map { CNLabeledValue(label: nil, value: $0 as NSString) }
        contact.phoneNumbers = ["555-0100", "555-0101"].map { CNLabeledValue(label: nil, value: CNPhoneNumber(stringValue: $0)) }
        contact.jobTitle = "Private"
        return contact
    }

    @Test func neverUnifiesCardsOrFetchesDetailsForUnmatchedNames() throws {
        let selected = card("Alex [B]", email: "chosen@example.test")
        let other = card("Alex [B]", email: "private@example.test")
        let different = card("Alex B", email: "Alex [B]@example.test")
        let ids = [selected.identifier, different.identifier]
        let picker = DirectorySearch.request(ids: nil, details: false)
        #expect(!picker.unifyResults)
        #expect(picker.predicate == nil)
        let query = try DirectorySearch("alex [b]", ids: ids)
        let results = try query.contacts { requested, details, visit in
            #expect(requested == (details ? [selected.identifier] : ids))
            let request = DirectorySearch.request(ids: requested, details: details)
            #expect(!request.unifyResults)
            #expect(request.predicate != nil)
            let keys = request.keysToFetch.compactMap { $0 as? String }
            #expect(keys.contains(CNContactPhoneNumbersKey) == details)
            #expect(keys.contains(CNContactEmailAddressesKey) == details)
            for card in [other, different, selected] {
                if !visit(card) { break }
            }
        }
        #expect(results == ["Alex [B] · chosen@example.test · 555-0100"])
    }

    @Test func changedOrMissingCardCannotDiscloseDetails() throws {
        let person = card("Alex", email: "hidden@example.test")
        let query = try DirectorySearch("alex", ids: [person.identifier])
        let results = try query.contacts { _, details, visit in
            if details { person.givenName = "Alexander" }
            _ = visit(person)
        }
        #expect(results.isEmpty)
        let stale = try DirectorySearch("alex", ids: ["gone"])
        let missing = try stale.contacts { _, details, visit in
            #expect(!details)
            _ = visit(person)
        }
        #expect(missing.isEmpty)
    }

    @Test func excerptsRespectBothLimitsAndNeverSplitAnAddress() throws {
        let query = try DirectorySearch("Day", ids: nil)
        let people = (0..<5).map { card("Day \($0)", email: String(repeating: "a", count: 299) + "@example.test") }
        let results = try query.contacts { ids, details, visit in
            if details { #expect(ids?.count == 3) }
            else { #expect(ids == nil) }
            for person in people {
                if !visit(person) { break }
            }
        }
        #expect(results.count == 3)
        #expect(results.allSatisfy { !$0.contains("aaaa") && $0.hasSuffix("555-0100") })
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let titles = ["a", "👋🏿", "e" + String(repeating: "\u{301}", count: 700)]
        let events = titles.map { DirectorySearch.Event(calendarID: "a", title: "Day " + String(repeating: $0, count: 500),
                                                        start: start, allDay: false) }
        let excerpts = try query.events(events, during: DirectorySearch.window(from: start))
        #expect(excerpts.count == 3)
        #expect(excerpts.allSatisfy { $0.contains("Day") && $0.count <= 300 && $0.utf8.count <= 1200 })
    }

    @Test func remindersKindAndDateParsing() throws {
        #expect(MacDirectory.Kind.reminders.rawValue == "reminders")
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let dateOnly = try MacDate.parse("2026-01-15", timeZone: utc)
        #expect(calendar.dateComponents([.year, .month, .day, .hour, .minute], from: dateOnly)
                == DateComponents(year: 2026, month: 1, day: 15, hour: 0, minute: 0))
        let endOfDay = try MacDate.parse("2026-01-15", endOfDay: true, timeZone: utc)
        #expect(calendar.isDate(endOfDay, inSameDayAs: dateOnly))
        #expect(calendar.component(.hour, from: endOfDay) == 23)
        let iso = try MacDate.parse("2026-01-15T10:30:45Z", timeZone: utc)
        #expect(iso == Date(timeIntervalSince1970: 1_768_473_045))
        let fractional = try MacDate.parse("2026-01-15T10:30:45.250Z", timeZone: utc)
        #expect(abs(fractional.timeIntervalSince(iso) - 0.25) < 0.001)
        let offset = try MacDate.parse("2026-01-15T04:30:45-06:00", timeZone: utc)
        #expect(offset == iso)
        for invalid in ["", "not a date", "2026-02-31", "2026-13-01"] {
            #expect(throws: (any Error).self) { try MacDate.parse(invalid, timeZone: utc) }
        }
    }

    @Test func calendarWindowDefaultsAndRejectsReversedRange() throws {
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let now = try #require(ISO8601DateFormatter().date(from: "2026-01-15T12:00:00Z"))
        func lookup(query: String = "", start: String? = nil, end: String? = nil) throws -> MacLookup {
            try #require(MacLookup(request: MacToolRequest(source: "calendar", query: query, start: start,
                                                           end: end, call: UUID()), bot: "test"))
        }
        let emptyWindow = try CalendarPlanner.window(for: try lookup(), now: now, timeZone: utc)
        #expect(emptyWindow.start == MacDate.startOfDay(for: now, timeZone: utc))
        #expect(emptyWindow.end == calendar.date(byAdding: .day, value: 14, to: emptyWindow.start))
        let searchWindow = try CalendarPlanner.window(for: try lookup(query: "meeting"), now: now, timeZone: utc)
        #expect(searchWindow.end == calendar.date(byAdding: .year, value: 1, to: searchWindow.start))
        let explicit = try CalendarPlanner.window(
            for: try lookup(start: "2026-02-01", end: "2026-02-01"), now: now, timeZone: utc)
        #expect(calendar.component(.day, from: explicit.start) == 1)
        #expect(calendar.component(.hour, from: explicit.end) == 23)
        #expect(calendar.isDate(explicit.start, inSameDayAs: explicit.end))
        #expect(throws: MacDateError.range) {
            _ = try CalendarPlanner.window(for: try lookup(start: "2026-02-02", end: "2026-02-01"),
                                           now: now, timeZone: utc)
        }
        #expect(throws: (any Error).self) {
            _ = try CalendarPlanner.window(for: try lookup(start: "bad"), now: now, timeZone: utc)
        }
    }

    @Test func calendarFiltersFormatsAndCapsOutput() throws {
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        let start = try MacDate.parse("2026-01-01T00:00:00Z", timeZone: utc)
        let end = try MacDate.parse("2026-01-31T23:59:59Z", timeZone: utc)
        func event(_ title: String, offset: TimeInterval, calendar: String = "Work",
                   allDay: Bool = false, location: String? = nil, notes: String? = nil) -> CalendarEventRecord {
            .init(id: title, title: title, start: start.addingTimeInterval(offset),
                  end: start.addingTimeInterval(offset + 3600), allDay: allDay,
                  calendarTitle: calendar, location: location, notes: notes)
        }
        let events = [
            event("Team sync", offset: 86_400, location: "Room 3", notes: String(repeating: "agenda ", count: 60)),
            event("Lunch", offset: 86_400 + 7200, calendar: "Personal"),
            event("Dinner", offset: 2 * 86_400, notes: "Bring dessert"),
            event("Before", offset: -86_400),
            event("After", offset: 40 * 86_400),
            event("Holiday", offset: 3 * 86_400, allDay: true, notes: "Closed")
        ]
        func lookup(query: String = "", filter: String? = nil, limit: Int? = nil) throws -> MacLookup {
            try #require(MacLookup(request: MacToolRequest(source: "calendar", query: query, limit: limit,
                                                           filter: filter, call: UUID()), bot: "test"))
        }
        let window = (start: start, end: end)
        let all = CalendarPlanner.filtered(events, lookup: try lookup(), window: window, limit: nil)
        #expect(all.map(\.title) == ["Team sync", "Lunch", "Dinner", "Holiday"])
        let work = CalendarPlanner.filtered(events, lookup: try lookup(filter: "work"), window: window, limit: nil)
        #expect(work.map(\.title) == ["Team sync", "Dinner", "Holiday"])
        let dinner = CalendarPlanner.filtered(events, lookup: try lookup(query: "dessert"), window: window, limit: nil)
        #expect(dinner.map(\.title) == ["Dinner"])
        let byCalendar = CalendarPlanner.filtered(events, lookup: try lookup(query: "personal"), window: window, limit: nil)
        #expect(byCalendar.map(\.title) == ["Lunch"])
        let byLocation = CalendarPlanner.filtered(events, lookup: try lookup(query: "room 3"), window: window, limit: nil)
        #expect(byLocation.map(\.title) == ["Team sync"])
        let byNotes = CalendarPlanner.filtered(events, lookup: try lookup(query: "agenda"), window: window, limit: nil)
        #expect(byNotes.map(\.title) == ["Team sync"])
        let limited = CalendarPlanner.filtered(events, lookup: try lookup(limit: 2), window: window, limit: 2)
        #expect(limited.map(\.title) == ["Team sync", "Lunch"])
        let formatted = CalendarPlanner.format(limited, totalMatched: 4, window: window, limit: 2, timeZone: utc)
        #expect(formatted.contains("2026-01-01 to 2026-01-31"))
        #expect(formatted.contains("4 events"))
        #expect(formatted.contains("showing 2"))
        #expect(formatted.contains("Team sync [Work]"))
        #expect(formatted.contains("Location: Room 3"))
        #expect(formatted.contains("Notes:"))
        let hasNotes = formatted.split(separator: "\n").first { $0.contains("Notes:") }
        #expect((hasNotes?.count ?? 0) <= "  Notes: ".count + 241)
        let allDay = CalendarPlanner.format([events[5]], totalMatched: 1, window: window, limit: 1, timeZone: utc)
        #expect(allDay.contains("All Day — Holiday [Work]"))

        let many = (0..<200).map { index in
            event("Event \(index) " + String(repeating: "long title ", count: 15),
                  offset: Double(86_400 + index * 60), notes: String(repeating: "detail ", count: 100))
        }
        let capped = CalendarPlanner.format(many, totalMatched: 200, window: window, limit: 200, timeZone: utc)
        #expect(capped.utf8.count <= 60_000)
        #expect(capped.contains("[Output shortened]"))
    }

    @Test func calendarCreationValidatesPayloadAndDefaultsEnd() throws {
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        let payload = JSONValue.object([
            "title": .string("Team sync"),
            "start": .string("2026-01-15T10:00:00Z"),
            "calendar": .string("Work"),
            "location": .string("Room 3"),
            "notes": .string("Agenda"),
            "all_day": .bool(false)
        ])
        let creation = try CalendarPlanner.creation(from: payload, timeZone: utc)
        #expect(creation.title == "Team sync")
        #expect(creation.end.timeIntervalSince(creation.start) == 3600)
        #expect(creation.calendarName == "Work")
        #expect(creation.location == "Room 3")
        #expect(creation.notes == "Agenda")
        #expect(!creation.allDay)
        let explicit = try CalendarPlanner.creation(from: .object([
            "title": .string("Trip"),
            "start": .string("2026-01-15"),
            "end": .string("2026-01-17"),
            "all_day": .bool(true)
        ]), timeZone: utc)
        #expect(explicit.allDay)
        #expect(explicit.end.timeIntervalSince(explicit.start) == 2 * 86_400)
        for bad in [nil, .object(["start": .string("2026-01-15T10:00:00Z")]),
                    .object(["title": .string("X")]),
                    .object(["title": .string("X"), "start": .string("nope")]),
                    .object(["title": .string("X"), "start": .string("2026-01-15T10:00:00Z"),
                             "end": .string("2026-01-15T09:00:00Z")])] as [JSONValue?] {
            #expect(throws: (any Error).self) { _ = try CalendarPlanner.creation(from: bad, timeZone: utc) }
        }
    }

    @Test func remindersFilterSortFormatAndComplete() throws {
        let base = Date(timeIntervalSince1970: 1_768_473_045)
        let records = [
            ReminderRecord(id: "r1", title: "Buy milk", listTitle: "Groceries", notes: nil,
                           due: base, dueHasTime: true, isCompleted: false, priority: 1),
            ReminderRecord(id: "r2", title: "Send report", listTitle: "Work", notes: nil,
                           due: nil, dueHasTime: false, isCompleted: false, priority: 0),
            ReminderRecord(id: "r3", title: "Buy milk", listTitle: "Groceries", notes: nil,
                           due: base, dueHasTime: false, isCompleted: true, priority: 0),
            ReminderRecord(id: "r4", title: "Buy milk", listTitle: "Work", notes: "secret notes",
                           due: nil, dueHasTime: false, isCompleted: false, priority: 0)
        ]
        func lookup(query: String = "", start: String? = nil, end: String? = nil,
                    filter: String? = nil, limit: Int? = nil,
                    action: String? = nil, payload: JSONValue? = nil) throws -> MacLookup {
            try #require(MacLookup(request: MacToolRequest(source: "reminders", query: query, start: start, end: end,
                                                           limit: limit, filter: filter, action: action,
                                                           payload: payload, call: UUID()), bot: "test"))
        }
        let open = ReminderPlanner.select(records, lookup: try lookup())
        #expect(open.map(\.id) == ["r1", "r4", "r2"])
        #expect(ReminderPlanner.select(records, lookup: try lookup(filter: "completed")).map(\.id) == ["r3"])
        #expect(ReminderPlanner.select(records, lookup: try lookup(filter: "all")).count == 4)
        #expect(ReminderPlanner.select(records, lookup: try lookup(payload: .object(["include_completed": .bool(true)]))).count == 4)
        #expect(ReminderPlanner.select(records, lookup: try lookup(filter: "groceries")).map(\.id) == ["r1"])
        #expect(ReminderPlanner.select(records, lookup: try lookup(query: "milk")).map(\.id) == ["r1", "r4"])
        #expect(ReminderPlanner.select(records, lookup: try lookup(query: "secret")).map(\.id) == ["r4"])
        #expect(ReminderPlanner.select(records, lookup: try lookup(start: "2026-01-15", end: "2026-01-15"), timeZone: .gmt).map(\.id) == ["r1"])
        #expect(ReminderPlanner.select(records, lookup: try lookup(start: "2026-01-16", end: "2026-01-20"), timeZone: .gmt).isEmpty)
        let formatted = ReminderPlanner.format(open, totalMatched: open.count, limit: 2, timeZone: .gmt)
        #expect(formatted.contains("[ ] Buy milk — Groceries"))
        #expect(formatted.contains("due 2026-01-15"))
        #expect(formatted.contains("ID: r1"))
        #expect(formatted.contains("showing 2"))
        let completed = ReminderPlanner.format([records[2]], totalMatched: 1, limit: 1)
        #expect(completed.contains("[x] Buy milk"))

        let creation = try ReminderPlanner.creation(from: .object([
            "title": .string("Call Sam"),
            "list": .string("Work"),
            "due": .string("2026-01-15"),
            "notes": .string("Ask about trip"),
            "priority": .number(2)
        ]), timeZone: .gmt)
        #expect(creation.title == "Call Sam")
        #expect(creation.listName == "Work")
        #expect(creation.due != nil && !creation.dueHasTime)
        #expect(creation.priority == 2)
        let timed = try ReminderPlanner.creation(from: .object([
            "title": .string("Call Sam"),
            "due": .string("2026-01-15T10:30:00Z")
        ]), timeZone: .gmt)
        #expect(timed.dueHasTime)
        #expect(throws: (any Error).self) { _ = try ReminderPlanner.creation(from: .object([:])) }
        #expect(throws: (any Error).self) {
            _ = try ReminderPlanner.creation(from: .object(["title": .string("X"), "due": .string("nope")]))
        }

        #expect(try ReminderPlanner.completionTarget(records, lookup: try lookup(query: "Send report")).id == "r2")
        #expect(try ReminderPlanner.completionTarget(records, lookup: try lookup(query: "rep")).id == "r2")
        #expect(try ReminderPlanner.completionTarget(records, lookup: try lookup(payload: .object(["id": .string("r4")]))).id == "r4")
        #expect(try ReminderPlanner.completionTarget(records, lookup: try lookup(query: "Buy milk", filter: "Work")).id == "r4")
        #expect(try ReminderPlanner.completionTarget(records, lookup: try lookup(query: "Buy milk", filter: "Groceries")).id == "r1")
        #expect(throws: (any Error).self) {
            _ = try ReminderPlanner.completionTarget(records, lookup: try lookup(query: "Send report", filter: "Groceries"))
        }
        #expect(throws: (any Error).self) {
            _ = try ReminderPlanner.completionTarget(records, lookup: try lookup(query: "Buy milk"))
        }
        #expect(throws: (any Error).self) {
            _ = try ReminderPlanner.completionTarget(records, lookup: try lookup(query: "missing"))
        }
        #expect(throws: (any Error).self) {
            _ = try ReminderPlanner.completionTarget(records, lookup: try lookup())
        }
    }

    @Test func contactsSearchAndFormattingCoverAllFields() throws {
        let first = ContactRecord(id: "1", name: "Alex Rivera", nickname: "Al", organization: "Acme",
                                  jobTitle: "Engineer", emails: ["alex@example.test", "a2@example.test"],
                                  phones: ["555-0100", "555-0101"], addresses: ["1 Main St, Springfield"],
                                  birthday: "1990-05-04", note: "Met on a ferry")
        let second = ContactRecord(id: "2", name: "Blair Chen", nickname: nil, organization: "Globex",
                                   jobTitle: "Designer", emails: ["blair@example.test"],
                                   phones: ["555-0200"], addresses: [], birthday: nil, note: nil)
        let records = [second, first]
        let all = ContactPlanner.select(records, words: "", limit: 25)
        #expect(all.matches.map(\.name) == ["Alex Rivera", "Blair Chen"])
        #expect(all.total == 2)
        for phrase in ["alex", "al", "acme", "engineer", "a2@example.test", "555-0101"] {
            let result = ContactPlanner.select(records, words: phrase, limit: 25)
            #expect(result.matches.map(\.id) == ["1"])
        }
        #expect(ContactPlanner.select(records, words: "blair", limit: 1).matches.map(\.id) == ["2"])
        #expect(ContactPlanner.select(records, words: "", limit: 1).total == 2)
        #expect(ContactPlanner.select(records, words: "nothing", limit: 25).matches.isEmpty)
        let formatted = ContactPlanner.format([first], totalMatched: 2, limit: 25)
        #expect(formatted.contains("Alex Rivera"))
        #expect(formatted.contains("Acme · Engineer"))
        #expect(formatted.contains("alex@example.test, a2@example.test"))
        #expect(formatted.contains("555-0100, 555-0101"))
        #expect(formatted.contains("1990-05-04"))
        #expect(formatted.contains("1 Main St"))
        #expect(formatted.contains("Met on a ferry"))
        #expect(formatted.contains("showing 1"))
        #expect(ContactPlanner.request(includeNote: true).keysToFetch.compactMap { $0 as? String }
            .contains(CNContactNoteKey))
        #expect(!ContactPlanner.request(includeNote: false).keysToFetch.compactMap { $0 as? String }
            .contains(CNContactNoteKey))
        #expect(!ContactPlanner.request().unifyResults)

        let contact = CNMutableContact()
        contact.givenName = "Alex"
        contact.familyName = "Rivera"
        contact.nickname = "Al"
        contact.organizationName = "Acme"
        contact.jobTitle = "Engineer"
        contact.emailAddresses = ["alex@example.test"].map { CNLabeledValue(label: nil, value: $0 as NSString) }
        contact.phoneNumbers = ["555-0100"].map { CNLabeledValue(label: nil, value: CNPhoneNumber(stringValue: $0)) }
        contact.birthday = DateComponents(year: 1990, month: 5, day: 4)
        let address = CNMutablePostalAddress()
        address.street = "1 Main St"
        address.city = "Springfield"
        contact.postalAddresses = [CNLabeledValue(label: nil, value: address)]
        let record = try #require(ContactPlanner.record(from: contact))
        #expect(record.name == "Alex Rivera")
        #expect(record.nickname == "Al")
        #expect(record.organization == "Acme")
        #expect(record.jobTitle == "Engineer")
        #expect(record.emails == ["alex@example.test"])
        #expect(record.phones == ["555-0100"])
        #expect(record.birthday == "1990-05-04")
        #expect(record.addresses.first?.contains("Main") == true)
    }
}
