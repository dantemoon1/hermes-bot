import Foundation
import HermesBotCore
import Testing
@testable import Hermes_Bot

@MainActor struct PhoneFeaturesTests {
    @Test func onlyExactNavigationDestinationsAreRecognized() throws {
        for screen in PhoneDestination.allCases {
            let url = try #require(URL(string: "hermie://" + screen.rawValue))
            #expect(PhoneDestination(url: url) == screen)
        }
        for text in ["hermie://health?log=1", "hermie://device#connect", "hermie://settings/",
                     "hermie://device:42", "hermie://someone@device", "hermie://alarm",
                     "hermie://device/connect", "https://health", "hermie://%68ealth"] {
            let url = try #require(URL(string: text))
            #expect(PhoneDestination(url: url) == nil)
        }
    }

    @Test func localCommandsStayDistinct() {
        // The before-dinner window ends at 6 PM local time.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let morning = Date(timeIntervalSince1970: 9 * 3600)
        for words in ["Can I fit in a run before dinner?", "Add water to Groceries", "When am I free tomorrow?"] {
            #expect(!WellnessCenter.matches(words))
            #expect(!OutingCenter.matches(words))
            #expect(DeviceAction.requested(by: words, now: morning, calendar: calendar) != nil)
        }
        for words in ["How did I sleep?", "Log 500 ml of water", "Compare my runs this week with last week"] {
            #expect(WellnessCenter.matches(words))
            #expect(!OutingCenter.matches(words))
        }
        for words in ["Coffee near my next meeting", "Start a 10 minute timer", "Directions to Lisbon Airport"] {
            #expect(OutingCenter.matches(words))
        }
    }
}
