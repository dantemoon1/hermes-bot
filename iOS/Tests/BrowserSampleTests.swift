#if DEBUG && targetEnvironment(simulator)
import CryptoKit
import HermesKit
import Testing
import UIKit
@testable import Hermes_Bot

struct BrowserSampleTests {
    @Test func flightDecisionStaysAboveTheFollowUpInHistory() {
        var rows: [TranscriptItem] = [.user(id: 1, text: "review_flight"), .activity(id: 2, tools: ["search_flights"]),
                                      .bot(id: 3, text: "A fare"), .user(id: 4, text: "Book it")]
        #expect(WatchFixture.flightAnchor(in: rows) == nil)
        rows += [.activity(id: 5, tools: ["review_flight"]), .bot(id: 6, text: "Ready")]
        #expect(WatchFixture.flightAnchor(in: rows) == "bot-6")
        rows += [.date(Date()), .user(id: 7, text: "Did that work?"), .activity(id: 8, tools: ["flight_status"]),
                 .bot(id: 9, text: "Confirmed")]
        #expect(WatchFixture.flightAnchor(in: rows) == "bot-6")
        rows += [.user(id: 10, text: "A day later"), .activity(id: 11, tools: ["review_flight"]), .bot(id: 12, text: "Changed")]
        #expect(WatchFixture.flightAnchor(in: rows) == "bot-12")
    }

    @Test func revisedOutcomeBelongsAfterTheLatestSelection() {
        for fits in [true, false] {
            for outcome in [WatchFixture.Stage.stopped, .booking, .confirmed, .expired] {
                var flight = FlightPlacement()
                flight.receive(.review, revision: 1, origin: "first", fits: false, stillPresent: false)
                flight.receive(.review, revision: 2, origin: "new", fits: fits, stillPresent: true)
                #expect(flight.anchor == (fits ? "first" : "new"))
                #expect(flight.updatedAbove == fits)
                flight.receive(.review, revision: 2, origin: "unrelated", fits: false, stillPresent: true)
                flight.receive(outcome, revision: nil, origin: "unrelated", fits: false, stillPresent: true)
                #expect(flight.anchor == "new")
                #expect(!flight.updatedAbove)
            }
        }
    }

    private func fixture(enabled: Bool = true, fixed: Bool = true, port: Int = 9123,
                         address: String = "127.0.0.1:9123", profile: String = "trips",
                         session: String = "chat-lake") -> WatchFixture? {
        WatchFixture(enabled: enabled, port: port, fixed: fixed, address: address, profile: profile, session: session)
    }

    @Test func onlyTheLoopbackTripCanWatch() {
        #expect(fixture()?.url.absoluteString == "http://127.0.0.1:9123/fixture")
        #expect(fixture(enabled: false) == nil)
        #expect(fixture(fixed: false) == nil)
        #expect(fixture(port: 9124) == nil)
        #expect(fixture(address: "example.org:9123") == nil)
        #expect(fixture(profile: "default") == nil)
        #expect(fixture(session: "chat-northstar") == nil)
    }

    @Test func confirmationRequiresMatchingTaskAndCompleteTerms() {
        func sample(_ total: Int) -> SampleFare {
            SampleFare(offer: "offer", merchant: "Northstar", traveler: "Alex", itinerary: "Seattle to Chicago",
                       seat: "Standard", terms: "Nonrefundable", method: "Visa •••• 4242", currency: "USD",
                       fare: 20800, taxes: 2000, fees: 0, total: total, session: "session", expires: 2_000_000_000)
        }
        var update = WatchFixture.Update(task: "trip", quote: sample(22800), state: .confirmed,
                                         frame: nil, jpeg: nil, time: nil)
        #expect(!update.matches("trip"))
        update.receipt = "DEMO"
        #expect(update.matches("trip"))
        #expect(!update.matches("other"))
        update.quote = sample(21800)
        #expect(!update.matches("trip"))
        #expect(!sample(Int.max).valid)
        #expect(!sample(-1).valid)
    }

    @Test func onlyTheDisplayedFlightCanBeSigned() throws {
        let fare = SampleFare(offer: "offer", merchant: "Northstar", traveler: "Alex",
                              itinerary: "Seattle → Chicago\n5 AM", seat: "Standard", terms: "Nonrefundable",
                              method: "Visa •••• 4242", currency: "USD", fare: 20800, taxes: 2000, fees: 0,
                              total: 22800, session: "session", expires: 2_000_000_000)
        let viewer = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(0..<32))
        // Verify the independent seller's test vector. Signatures can vary across implementations.
        let signature = try #require(Data(base64Encoded:
            "tO+SOMOdWakM3JJ64yfFKFqjpezjDhJLCW4XPwgwqByojyMNoKu/SE/l+c4+AGp6FGZpfhfwx44/lSgx99SzBA=="))
        let bytes = try fare.approvalData(task: "trip", viewer: viewer)
        #expect(key.publicKey.isValidSignature(signature, for: bytes))
        #expect(try fare.approvalData(task: "other", viewer: viewer) != bytes)
        #expect(try fare.approvalData(task: "trip", viewer: UUID()) != bytes)
    }

    @Test func duffelShowsBothLocalDatesAndRejectsConflictingTerms() throws {
        func flight(override: String = "null") -> SampleFare {
            SampleFare(offer: "off_example", merchant: "Duffel Airways",
                       traveler: #"{"given_name":"Alex","family_name":"Chen","id":"pas_test"}"#,
                       itinerary: #"["SEA","ORD","2027-01-27T20:07:00","2027-01-28T02:22:00","ZZ","4541","ZZ","4541"]"#,
                       seat: #"["Basic","Y20","economy",[{"type":"carry_on","quantity":1},{"type":"checked","quantity":1}]]"#,
                       terms: #"[{"refund_before_departure":{"allowed":false},"change_before_departure":{"allowed":false}},{"refund_before_departure":\#(override)},{}]"#,
                       method: "Duffel test balance", currency: "USD", fare: 10938, taxes: 1969,
                       fees: 0, total: 12907, session: "chat", expires: 2_000_000_000)
        }
        let fare = flight()
        let route = try #require(DuffelFlight(fare))
        #expect(route.departure.time == "8:07 PM")
        #expect(route.arrival.time == "2:22 AM")
        #expect(route.arrival.date == "Jan 28, 2027")
        #expect(route.terms == "Nonrefundable · No changes")
        #expect(!flight(override: #"{"allowed":true}"#).valid)
        let pending = WatchFixture.Update(task: "task", quote: fare, state: .booking, frame: nil, jpeg: nil, time: nil)
        #expect(pending.matches("task", duffel: true))
        #expect(!pending.matches("task"))
        let viewer = UUID()
        let message = try fare.approvalData(task: "task", viewer: viewer)
        var changed = fare
        changed.revision = 1
        let first = try changed.approvalData(task: "task", viewer: viewer)
        #expect(first != message)
        changed.revision = 3
        #expect(try changed.approvalData(task: "task", viewer: viewer) != first)
        changed.revision = 0
        #expect(!changed.valid)
        #expect(message.starts(with: Data("Hermie.DuffelSandbox.book.v1".utf8).base64EncodedString().utf8))
    }

    @MainActor @Test func clearOnEveryBoundaryAndRequireAFreshImage() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 1000, height: 800), format: format)
            .jpegData(withCompressionQuality: 0.7) { _ in }
        var page = WatchFrame()
        let live = WatchFixture.Update(state: .summary, frame: "a", jpeg: image, time: 100)
        let unchanged = WatchFixture.Update(state: .summary, frame: "a", jpeg: nil, time: nil)
        for state in [WatchFixture.Stage.private, .entry, .review, .confirmed, .expired, .loading, .offline, .stopped, .busy, .done] {
            page.accept(live, watching: true)
            page.accept(unchanged, watching: true)
            #expect(page.image != nil)
            page.accept(.init(state: state, frame: "a", jpeg: image, time: 100), watching: true)
            #expect(page.image == nil && page.captured == nil && page.id == nil)
            page.accept(unchanged, watching: true)
            #expect(page.image == nil)
        }
        page.accept(live, watching: true)
        page.accept(live, watching: false)
        #expect(page.image == nil)
        page.accept(live, watching: true)
        page.accept(.init(state: .flights, frame: "b", jpeg: Data(), time: nil), watching: true)
        #expect(page.image == nil)
    }
}
#endif
