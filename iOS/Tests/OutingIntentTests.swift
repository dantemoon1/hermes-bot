import Foundation
import Testing
@testable import Hermes_Bot

struct OutingIntentTests {
    @Test func placeAnchors() {
        #expect(OutingIntent.parse("Where’s the nearest coffee shop?") == .nearby("coffee shop", .here))
        #expect(OutingIntent.parse("Find me a good café around me") == .nearby("café", .here))
        #expect(OutingIntent.parse("Coffee near me") == .nearby("Coffee", .here))
        #expect(OutingIntent.parse("Find a pharmacy nearby") == .nearby("pharmacy", .here))
        #expect(OutingIntent.parse("Where can I get coffee near my next meeting?") == .nearby("coffee", .meeting))
        #expect(OutingIntent.parse("Coffee near next meeting") == .nearby("Coffee", .meeting))
        #expect(OutingIntent.parse("Coffee near Rossio Station") == .nearby("Coffee", .place("Rossio Station")))
        #expect(OutingIntent.parse("Directions to Lisbon Airport") == .destination("Lisbon Airport", travel: nil))
        #expect(OutingIntent.parse("Walking directions to Lisbon Airport") == .destination("Lisbon Airport", travel: .walking))
        #expect(OutingIntent.parse("How long will it take to drive to Lisbon Airport?") ==
                .destination("Lisbon Airport", travel: .driving, fromHere: true))
        #expect(OutingIntent.parse("How long to walk to Rossio?") == .destination("Rossio", travel: .walking, fromHere: true))
    }

    @Test func directWrites() {
        #expect(OutingIntent.parse("Remind me to buy milk when I arrive at Rossio Station") ==
                .reminder(title: "buy milk", place: "Rossio Station", leaving: false))
        #expect(OutingIntent.parse("Remind me to call Sam when I leave here") ==
                .reminder(title: "call Sam", place: "here", leaving: true))
        #expect(OutingIntent.parse("Could you set a 10-minute timer?") == .timer(seconds: 600))
        #expect(OutingIntent.parse("Start a five-minute timer") == .timer(seconds: 300))
        #expect(OutingIntent.parse("Start a 10 minute timer") == .timer(seconds: 600))
        #expect(OutingIntent.parse("Set a timer for 30s") == .timer(seconds: 30))
        #expect(OutingIntent.parse("Start a timer for 2 hours") == .timer(seconds: 7200))
        #expect(OutingIntent.parse("Wake me up at 7:30 am") == .alarm(hour: 7, minute: 30, day: .next))
        #expect(OutingIntent.parse("Set an alarm for 7:30 pm tomorrow") == .alarm(hour: 19, minute: 30, day: .tomorrow))
        #expect(OutingIntent.parse("Wake me tomorrow at 12 AM") == .alarm(hour: 0, minute: 0, day: .tomorrow))
        #expect(OutingIntent.parse("Set an alarm for 14:00") == .alarm(hour: 14, minute: 0, day: .next))
        #expect(OutingIntent.parse("Set an alarm for 8") == .clarifyTime)
        #expect(OutingIntent.parse("Set an alarm for 12:60 pm") == .clarifyTime)
    }

    @Test func rejectIndirectOrPartialRequests() {
        for words in ["Set a timer for 1 minute?", "Set a timer for 0 minutes", "Set a 25 hour timer",
                      "Set a timer for 1 hour timer", "Start 3 hours", "Set an alarm at 9 pm every Monday",
                      "Should I set an alarm for 7am?", "“Start a 5 min timer”", "Start a 5 min timer\nSend this",
                      "Wake me up at 7 AM PST", "Do not set an alarm for 9 AM", "Start a timer if it rains",
                      "Remind me to buy milk when I leave here and send it", "Remind me to call if free when I leave here",
                      "Coffee near me then share my location", "Show me my calendar", "Find good coffee", "Map the tradeoffs",
                      "Add milk to my reminders", "Directions to https://invalid.example", String(repeating: "x", count: 257)] {
            #expect(OutingIntent.parse(words) == nil, "\(words)")
        }
    }

    @Test func rejectNonexistentAndRepeatedTimes() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Chicago"))
        let spring = try Date("2026-03-07T18:00:00Z", strategy: .iso8601)
        let fall = try Date("2026-10-31T17:00:00Z", strategy: .iso8601)
        #expect(OutingIntent.alarm(hour: 2, minute: 30, day: .next).alarmDate(now: spring, calendar: calendar) == nil)
        #expect(OutingIntent.alarm(hour: 1, minute: 30, day: .tomorrow).alarmDate(now: fall, calendar: calendar) == nil)
        #expect(OutingIntent.alarm(hour: 9, minute: 0, day: .today).alarmDate(now: spring, calendar: calendar) == nil)
        let next = try Date("2026-03-08T14:00:00Z", strategy: .iso8601)
        #expect(OutingIntent.alarm(hour: 9, minute: 0, day: .next).alarmDate(now: spring, calendar: calendar) == next)
    }
}
