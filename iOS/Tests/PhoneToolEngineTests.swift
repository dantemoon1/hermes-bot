import Foundation
import Testing
@testable import Hermes_Bot

struct PhoneToolEngineTests {
    @Test func parseISO8601AndDateRangeSupportArbitraryWindows() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .gmt
        let defaultStart = Date(timeIntervalSince1970: 1_765_000_000)

        let week = try #require(PhoneToolEngine.parseRange(start: "2026-12-15", end: "2026-12-22", defaultStart: defaultStart, defaultDays: 7, calendar: cal))
        #expect(week.1 > week.0)

        let month = try #require(PhoneToolEngine.parseRange(start: "2026-11-01", end: "2026-12-15", defaultStart: defaultStart, defaultDays: 14, calendar: cal))
        #expect(month.1.timeIntervalSince(month.0) > 40 * 86400)

        // Default Health range with defaultEnd includes today up to `now` (not truncated at midnight today).
        let midday = Date(timeIntervalSince1970: 1_765_800_000) // midday UTC
        let fourteenAgo = cal.date(byAdding: .day, value: -14, to: cal.startOfDay(for: midday))!
        let defaultHealth = try #require(PhoneToolEngine.parseRange(start: nil, end: nil, defaultStart: fourteenAgo, defaultDays: 14, defaultEnd: midday, calendar: cal))
        #expect(defaultHealth.0 == fourteenAgo)
        #expect(defaultHealth.1 == midday)
        #expect(defaultHealth.1 > cal.startOfDay(for: midday))

        // Reversed range and >366 days are rejected.
        #expect(PhoneToolEngine.parseRange(start: "2026-12-22", end: "2026-12-15", defaultStart: defaultStart, defaultDays: 7, calendar: cal) == nil)
        #expect(PhoneToolEngine.parseRange(start: "2025-01-01", end: "2026-12-31", defaultStart: defaultStart, defaultDays: 7, calendar: cal) == nil)
    }

    @Test func calendarAndRemindersHaveNoEightItemCap() {
        let base = Date(timeIntervalSince1970: 1_765_000_000)
        let events = (0..<25).map { i in
            PhoneToolEngine.CalendarItem(
                start: base.addingTimeInterval(Double(i) * 3600),
                end: base.addingTimeInterval(Double(i) * 3600 + 1800),
                allDay: false,
                title: "Meeting \(i + 1)",
                calendar: "Work",
                location: nil,
                notes: nil
            )
        }
        let calOut = PhoneToolEngine.formatCalendar(events, start: base, end: base.addingTimeInterval(30 * 3600), limit: 50, timeZone: .gmt)
        #expect(calOut.contains("Meeting 1"))
        #expect(calOut.contains("Meeting 25"))
        #expect(!calOut.contains("More events follow"))

        let reminders = (0..<20).map { i in
            PhoneToolEngine.ReminderItem(id: "rem-\(i)", title: "Item \(i + 1)", list: "Groceries", due: nil, completed: false, notes: nil)
        }
        let remOut = PhoneToolEngine.formatReminders(reminders, limit: 50, timeZone: .gmt)
        #expect(remOut.contains("Item 1"))
        #expect(remOut.contains("Item 20"))
        #expect(remOut.contains("rem-19"))
    }

    @Test func contactsReturnsAllMatchesAndMultipleNumbersNeverAmbiguous() {
        let sams = [
            PhoneToolEngine.ContactItem(
                name: "Sam Rivera", nickname: "", organization: "Acme", jobTitle: "Lead",
                phones: [("mobile", "+1 555-0100"), ("work", "+1 555-0199 x204")],
                emails: [("work", "sam@acme.example"), ("home", "sam@home.example")],
                birthday: "1990-05-12"
            ),
            PhoneToolEngine.ContactItem(
                name: "Sam Chen", nickname: "Sammy", organization: "", jobTitle: "",
                phones: [("mobile", "+1 555-0200")],
                emails: [("personal", "chen@example.com")],
                birthday: nil
            ),
        ]
        let out = PhoneToolEngine.formatContacts(sams, query: "Sam", limit: 50)
        #expect(out.contains("Sam Rivera"))
        #expect(out.contains("Sam Chen"))
        #expect(out.contains("+1 555-0199 x204"))
        #expect(out.contains("sam@acme.example"))
        #expect(out.contains("chen@example.com"))
    }

    @Test func healthWindowAndMetricSelectionSupportMultiWeekTrends() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .gmt
        let start = Date(timeIntervalSince1970: 1_762_000_000)
        let end = start.addingTimeInterval(30 * 86400)
        let window = WellnessWindow(start: start, end: end, calendar: cal)
        #expect(window.dates.count == 31)

        let picked = PhoneToolEngine.selectHealthMetrics(query: "recovery and runs", filter: nil, available: Set(WellnessMetric.allCases))
        #expect(picked.contains(.sleep))
        #expect(picked.contains(.restingHeart))
        #expect(picked.contains(.variability))
        #expect(picked.contains(.runs))
    }

    @Test func joinBoundedCapsLargeOutputsUnderSixtyKB() {
        let lines = (0..<2000).map { "Line \($0): " + String(repeating: "x", count: 80) }
        let out = PhoneToolEngine.joinBounded(lines)
        #expect(out.utf8.count <= PhoneToolEngine.maxOutputBytes)
        #expect(out.hasSuffix("[Output shortened]"))

        // Single huge multibyte UTF-8 / emoji line must truncate cleanly without crashing.
        let giantEmojiLine = String(repeating: "👨‍👩‍👧‍👦🎉", count: 5_000)
        let emojiOut = PhoneToolEngine.joinBounded([giantEmojiLine])
        #expect(emojiOut.utf8.count <= PhoneToolEngine.maxOutputBytes)
        #expect(emojiOut.hasSuffix("[Output shortened]"))
    }

    @Test func selectHealthMetricsDoesNotReturnUnrelatedMetricsWhenRequestedMetricIsMissing() {
        let result = PhoneToolEngine.selectHealthMetrics(query: "sleep", filter: nil, available: [.steps])
        #expect(result.isEmpty)

        // Generic query with no metric keyword still returns all available metrics.
        let generic = PhoneToolEngine.selectHealthMetrics(query: "overall summary", filter: nil, available: [.steps, .sleep])
        #expect(generic == [.steps, .sleep])
    }

    @Test func shortWellnessWindowPreservesSubDayStartAndDoesNotCrash() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .gmt
        // Start at 15:00 UTC, end 2 days later.
        let start = Date(timeIntervalSince1970: 1_765_033_200)
        let end = start.addingTimeInterval(2 * 86400)
        let window = WellnessWindow(start: start, end: end, calendar: cal)
        #expect(window.start == start)
        #expect(window.dates.count == 3)

        let sleep = WellnessSeries(metric: .sleep, window: window, values: [420, 440, 410])
        let workouts = WellnessSeries(metric: .workouts, window: window, values: [30, nil, 45])
        #expect(sleep.previous.count == 3)
        #expect(sleep.recent.isEmpty)
        #expect(sleep.peak == nil)
        #expect(sleep.sentence(.today) == nil)
        let report = WellnessReport(series: [sleep, workouts])
        #expect(report.overlap == nil)
    }

    @MainActor @Test func clockMatchingPreservesAlarmKitWithoutHijackingPlaces() {
        #expect(OutingCenter.matchesClock("Wake me at 7 am"))
        #expect(OutingCenter.matchesClock("Set a 5 minute timer"))
        #expect(!OutingCenter.matchesClock("Find a sushi place near me"))
        #expect(!OutingCenter.matchesClock("Coffee near my next meeting"))
    }
}
