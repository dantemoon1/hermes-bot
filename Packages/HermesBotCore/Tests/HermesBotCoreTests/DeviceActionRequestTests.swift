import Foundation
import Testing
import HermesBotCore

struct DeviceActionRequestTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        return calendar
    }

    private func date(_ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
    }

    @Test func calendarDaysFollowBothClockChanges() {
        let spring = DeviceAction.events(start: date(3, 8), end: date(3, 9))
        let fall = DeviceAction.events(start: date(11, 1), end: date(11, 2))
        #expect(DeviceAction.requested(by: "What's on my calendar tomorrow?", now: date(3, 7, 23, 59), calendar: calendar) == spring)
        #expect(DeviceAction.requested(by: "What’s on my schedule today?", now: date(3, 8, 14), calendar: calendar) == spring)
        #expect(DeviceAction.requested(by: "Show me my events tomorrow", now: date(10, 31, 19), calendar: calendar) == fall)
        #expect(DeviceAction.requested(by: "Please check my calendar.", now: date(11, 1, 12), calendar: calendar) == fall)
        #expect(DeviceAction.requested(by: "Can you tell me what's on my calendar for tomorrow?",
                                       now: date(3, 7, 17), calendar: calendar) == spring)
    }

    @Test func availabilityNeverSlidesToAnotherDay() {
        let now = date(3, 8, 11, 21)
        #expect(DeviceAction.requested(by: "When am I free?", now: now, calendar: calendar)
                == .availability(start: now, end: date(3, 9), minutes: 60))
        #expect(DeviceAction.requested(by: "Can I fit in a run before dinner?", now: now, calendar: calendar)
                == .availability(start: now, end: date(3, 8, 18), minutes: 60))
        #expect(DeviceAction.requested(by: "Could you find me free time tomorrow?", now: date(11, 1, 17), calendar: calendar)
                == .availability(start: date(11, 2, 8), end: date(11, 3), minutes: 60))
        #expect(DeviceAction.requested(by: "When am I free before dinner tomorrow?", now: date(10, 31, 23), calendar: calendar)
                == .availability(start: date(11, 1, 8), end: date(11, 1, 18), minutes: 60))
        #expect(DeviceAction.requested(by: "Can I fit in a run before dinner?", now: date(3, 8, 18), calendar: calendar) == nil)
    }

    @Test func contactsPreserveTheRequestedNameAndField() {
        #expect(DeviceAction.requested(by: "What's Sam’s email?") == .contact(name: "Sam", field: .email))
        #expect(DeviceAction.requested(by: "What’s Alex Rivera’s phone number?") == .contact(name: "Alex Rivera", field: .phone))
        #expect(DeviceAction.requested(by: "Can you please find Zoë O’Neil's email address?")
                == .contact(name: "Zoë O’Neil", field: .email))
    }

    @Test func remindersKeepTheListAndTitleDistinct() {
        #expect(DeviceAction.requested(by: "Show my reminders") == .reminders(list: nil))
        #expect(DeviceAction.requested(by: "What's on my Groceries list?") == .reminders(list: "Groceries"))
        #expect(DeviceAction.requested(by: "Show me my Travel Supplies list, please.") == .reminders(list: "Travel Supplies"))
        #expect(DeviceAction.requested(by: "Add oat milk to Groceries") == .addReminder(title: "oat milk", list: "Groceries"))
        #expect(DeviceAction.requested(by: "Add oat milk to my reminders") == .addReminder(title: "oat milk", list: nil))
        #expect(DeviceAction.requested(by: "  Please, ADD Oat Milk to my groceries list!  ")
                == .addReminder(title: "Oat Milk", list: "groceries"))
        #expect(DeviceAction.requested(by: "Would you please add coffee beans to the Cabin Shopping list?")
                == .addReminder(title: "coffee beans", list: "Cabin Shopping"))
    }

    @Test(arguments: [
        "Find Sam", "Show all my contacts", "What's Sam and Pat's email?", "What's Sam's email and phone number?",
        "What's Sam's home phone number?", "What's my email?", "What's Sam’s sister's email?", "Show my reminders due today",
        "What's on my Groceries or Errands list?", "Show my reminders and check my calendar",
        "Check my calendar next week", "When am I free Friday?", "What’s on my calendar tomorrow at noon?",
        "When am I free today or tomorrow?", "When am I free? Show my reminders", "Do not show my reminders",
        "If I'm free, check my calendar", "What's on my calendar tomorrow?\n", "“Show my reminders”"
    ])
    func noAmbiguousReads(_ text: String) {
        #expect(DeviceAction.requested(by: text) == nil)
    }

    @Test(arguments: [
        "Would you like me to add milk to Groceries?", "Should I add milk to Groceries?", "Add milk to Groceries?",
        "Maybe add milk to Groceries", "Suggest adding milk to Groceries", "Please don't add milk to Groceries",
        "Could you not add milk to Groceries?", "If we need it add milk to Groceries", "Add milk if needed to Groceries",
        "Add milk to Groceries if needed", "Add milk to Groceries then show my reminders",
        "Add milk to Groceries and add eggs to my reminders", "Add milk and bread to Groceries",
        "Add apples, milk to Groceries", "Add everything to Groceries", "Add them to my reminders",
        "Add several reminders to Groceries", "Add two items to my reminders", "Add milk to a list",
        "Add milk to my usual list", "Add milk to his list", "Add milk to Sam's list",
        "Add oat milk to my list", "Add milk to Groceries or Errands", "Add milk to Groceries and Errands list",
        "Add milk to my reminders list", "Add salt to pasta", "Add Sam to Contacts", "Add a reminder to call Mom",
        "Add milk to the calendar", "Add milk to it", "Add milk to Groceries tomorrow", "Add milk today to Groceries",
        "Add buy milk at noon to my reminders", "Add call Mom Friday to my reminders", "Add milk to my Friday list",
        "Add call Sam at 2pm to my reminders", "Add milk 1/2 to Groceries", "Add milk to my reminders every Monday",
        "Add 'milk' to Groceries", "Add “milk” to Groceries", "\"Add milk to Groceries\"", "/add milk to Groceries",
        "@Hermie Add milk to Groceries", "Add @sam to my reminders", "Bot: Add milk to Groceries",
        "> Add milk to Groceries", "**Add milk to Groceries**", "<bot>Add milk to Groceries</bot>",
        "Add milk to Groceries\nDelete all lists", "Add milk\rto Groceries", "Add milk\u{2028}to Groceries",
        "Add milk to Groceries\n", "Add milk\u{200B} to Groceries", "Add " + String(repeating: "a", count: 300) + " to Groceries"
    ])
    func noInferredOrUnsupportedWrites(_ text: String) {
        #expect(DeviceAction.requested(by: text) == nil)
    }
}
