import HermesBotCore
import CoreLocation
import Foundation
import MapKit
import Testing
@testable import Hermes_Bot

@MainActor
struct OutingTests {
    @Test func permissionsAreSpecificToTheRequest() {
        #expect(OutingIntent.parse("Coffee near me")?.access == .location)
        #expect(OutingIntent.parse("Coffee near my next meeting")?.access == nil)
        #expect(OutingIntent.parse("Coffee near my next meeting")?.source == "calendar")
        #expect(OutingIntent.parse("Walking directions to Rossio Station")?.access == nil)
        #expect(OutingIntent.parse("How long to walk to Rossio Station?")?.access == .location)
        #expect(OutingIntent.parse("Remind me to call Sam when I leave here")?.source == "reminders")
        #expect(OutingIntent.parse("Remind me to call Sam when I leave here")?.access == .location)
        #expect(OutingIntent.parse("Remind me to call Sam when I leave Rossio")?.access == nil)
        #expect(OutingIntent.parse("Set a 5 min timer")?.access == .alarms)
        #expect(OutingIntent.parse("Wake me up at 7:30 am")?.access == .alarms)
    }

    @Test func validateOneFix() {
        let now = Date.now
        func valid(age: Double = 1, accuracy: Double = 30, latitude: Double = 40, precise: Bool = false) -> Bool {
            let location = CLLocation(coordinate: .init(latitude: latitude, longitude: -73), altitude: 0,
                                      horizontalAccuracy: accuracy, verticalAccuracy: 0, timestamp: now.addingTimeInterval(-age))
            return OutingLocation.usable(location, now: now, precise: precise)
        }
        #expect(valid(accuracy: 2000))
        #expect(!valid(accuracy: 2000, precise: true))
        #expect(valid(age: 60, accuracy: 100, precise: true))
        #expect(!valid(age: 61))
        #expect(!valid(age: -1))
        #expect(!valid(accuracy: -1))
        #expect(!valid(accuracy: 3001))
        #expect(!valid(latitude: 91))
    }

    private func sample() -> OutingCenter {
        let center = OutingCenter(sample: true)
        center.valid = { true }
        return center
    }

    private func settle(_ request: OutingRequest) async {
        for _ in 0..<100 {
            guard case .loading = request.state else { return }
            await Task.yield()
        }
        Issue.record("Request did not settle")
    }

    @Test func detailsFollowSelectionWithoutLookingUpTheLocationAnchor() {
        let point = CLLocation(latitude: 41.8796, longitude: -87.6237)
        let first = MKMapItem(location: point, address: nil)
        let second = MKMapItem(location: point, address: nil)
        let origin = OutingPlace("Current location", item: first, fix: point)
        #expect(origin.detailItem == nil)
        let places = OutingPlaces("Nearby", pins: [
            OutingPlace("First", item: first, travel: "3 min walk"),
            OutingPlace("Second", item: second, travel: "4 min walk")
        ], origin: origin)
        #expect(places.selected.detailItem === first)
        places.selection = 1
        #expect(places.selected.detailItem === second)
        #expect(places.selected.travel == "4 min walk")
        #expect(places.origin?.detailItem == nil)
    }

    @Test func offlineSelectionAndDirectionPreview() async {
        let center = sample()
        let meeting = center.begin("Coffee near my next meeting")
        await settle(meeting)
        guard case .places(let places) = meeting.state else { Issue.record("Expected fictional places"); return }
        #expect(!center.locationEnabled)
        #expect(places.pins.count == 3 && places.pins.allSatisfy { $0.item == nil && $0.detailItem == nil })
        places.selection = 1
        #expect(places.selected.travel == "6 min walk")
        meeting.choose(places)
        #expect(places.showingRoute)
        center.cancelAll()
        meeting.choose(places)
        #expect(places.showingRoute)
        #expect(!meeting.active)
    }

    @Test func permissionIsExplicitAndScoped() async {
        let center = sample()
        let first = center.begin("Coffee near me")
        guard case .ask(.location) = first.state else { Issue.record("Expected first use"); return }
        first.decline()
        first.allow()
        #expect(!center.locationEnabled)
        let second = center.begin("Coffee near me")
        second.allow()
        second.allow()
        await settle(second)
        #expect(center.locationEnabled)
        #expect(!center.alarmsEnabled)
        center.scope = "new account"
        #expect(!second.active)
        #expect(!center.locationEnabled)
    }

    @Test func singleUseTimerReceipt() async {
        let center = sample()
        let request = center.begin("Set a timer for 2 minutes")
        guard case .ask(.alarms) = request.state else { Issue.record("Expected first use"); return }
        request.allow()
        request.allow()
        await settle(request)
        guard case .scheduled(let date, 120, false) = request.state else { Issue.record("Expected timer"); return }
        #expect(!request.reserve())
        request.undo()
        request.undo()
        guard case .scheduled(let original, 120, true) = request.state else { Issue.record("Expected cancellation"); return }
        #expect(date == original)
        #expect(!request.reserve())
    }

    @Test func reminderRequiresSelectionAndSurvivesDuplicateTaps() async {
        let center = sample()
        let request = center.begin("Remind me to buy milk when I arrive at Rossio Station")
        await settle(request)
        guard case .places(let places) = request.state else { Issue.record("Expected place"); return }
        request.choose(places)
        request.choose(places)
        await settle(request)
        guard case .saved("Rossio Station", nil, false) = request.state else { Issue.record("Expected receipt"); return }
        request.undo()
        request.undo()
        await settle(request)
        request.choose(places)
        guard case .saved("Rossio Station", nil, true) = request.state else { Issue.record("Expected removed receipt"); return }
        #expect(!request.reserve())
    }

    @Test func cancelBeforeGrantAndDisableBeforeSubmission() async {
        let center = sample()
        let pending = center.begin("Wake me up at 7:30 am")
        pending.allow()
        center.cancelAll()
        await Task.yield()
        #expect(!center.alarmsEnabled && !pending.active)
        await center.setAlarms(true)
        let request = center.begin("Set a 2 minute timer")
        await center.setAlarms(false)
        #expect(!request.active)
        #expect(!request.reserve())
        center.valid = { false }
        let closed = center.begin("Coffee near my next meeting")
        #expect(!closed.active)
    }
}

extension OutingTests {
    @Test func suggestionsAndExplicitFilters() {
        func mode(_ words: String) -> CoffeeSearch? {
            var coffee: CoffeeSearch?
            _ = OutingIntent.parse(words, coffee: &coffee)
            return coffee
        }
        #expect(mode("Can you find me some cute cafes near me?") == .atmosphere)
        #expect(mode("Find a cozy café near Rossio Station") == .atmosphere)
        #expect(OutingIntent.parse("Cute cafes near my next meeting") == .nearby("cafes", .meeting))
        #expect(mode("Coffee near me") == .nearby)
        #expect(mode("Coffee near Good Shepherd Church") == .nearby)
        #expect(mode("Closest coffee near me") == nil)
        #expect(mode("Where should I get coffee near my next meeting?") == .recommend)
        #expect(mode("Where would I like to get coffee?") == .recommend)
        #expect(mode("Recommend a café near Rossio Station") == .recommend)
        #expect(mode("Coffee near me, skip chains") == .filter(.fewerChains))
        #expect(mode("Suggest coffee near me, no Starbucks.") == .filter(.avoid("Starbucks")))
        #expect(OutingIntent.parse("Coffee near Rossio Station, skip chains") == .nearby("Coffee", .place("Rossio Station")))
        #expect(mode("Recommend a pharmacy") == nil)
        #expect(mode("Tell me if I should get coffee near my next meeting") == nil)
        #expect(mode("Coffee near me and tell a friend") == nil)
    }

    @Test func rankBeforeTruncationAndNeverInventAPlace() {
        let pins = ["Starbucks", "Dessert shop", "Rue Café", "Rue Cafe", "Cotti Coffee", "River Coffee Roasters", "Coffee Bakery"].map { OutingPlace($0) }
        func names(_ hint: CoffeePreference?) -> [String] { CoffeePicks(pins, preference: hint).places.map(\.name) }
        let onlyChain = [OutingPlace("Starbucks")]
        #expect(CoffeePicks(onlyChain, preference: .fewerChains, explicitFilter: true).places.isEmpty)
        #expect(CoffeePicks(onlyChain, preference: .fewerChains).places.count == 1)
        #expect(CoffeePicks(pins, preference: .avoid("Starbucks")).summary == "I skipped Starbucks.")
        #expect(CoffeePicks(pins, preference: .favorite("Rue Cafe")).summary == "I put Rue Café first.")
        #expect(names(nil) == ["Starbucks", "Rue Café", "Cotti Coffee"])
        #expect(names(.fewerChains) == ["Rue Café", "River Coffee Roasters", "Coffee Bakery"])
        #expect(names(.avoid("Starbucks")).first == "Rue Café")
        #expect(names(.roaster).first == "River Coffee Roasters")
        #expect(names(.bakery).first == "Coffee Bakery")
        #expect(names(.favorite("rue cafe")).first == "Rue Café")
        #expect(names(.favorite("Never Listed")) == names(nil))
        #expect(CoffeePicks(pins, preference: .favorite("Never Listed")).summary?.contains("No match") == true)
    }
}

extension OutingTests {
    @Test func coffeeRecommendationsUseOnlyComparableWalks() {
        let candidates = ["Cotti Coffee", "Cloud Coffee Roasters", "Rain Café"].map { OutingPlace($0) }
        let picks = CoffeePicks(candidates, preference: .roaster)
        var pins = picks.places
        pins[0].walkMinutes = 4
        pins[1].walkMinutes = 3
        #expect(picks.reply(for: pins, atmosphere: false) == picks.summary)
        pins[2].walkMinutes = 5
        #expect(picks.reply(for: pins, atmosphere: false)?.contains("a minute farther than Cotti Coffee") == true)
        #expect(picks.reply(for: pins, atmosphere: true)?.contains("look like inside") == true)
        let local = CoffeePicks(candidates, preference: .fewerChains)
        var tied = local.places
        tied[0].walkMinutes = 4
        tied[1].walkMinutes = 4
        #expect(local.reply(for: tied, atmosphere: false)?.contains("both a 4-minute walk") == true)
        let basic = CoffeePicks(candidates, preference: nil)
        #expect(basic.reply(for: basic.places, atmosphere: false) == nil)
    }
}
