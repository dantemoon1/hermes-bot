import Foundation
import HermesBotUI
import HermesKit
import Testing
@testable import HermesBotCore

private final class MockCalendarBackend: CardCalendarBackend, @unchecked Sendable {
    private let lock = NSLock()
    var auth: CardCalendarAuthorization = .notDetermined
    var grantOnRequest = true
    var requestCount = 0
    var existingURLs: Set<String> = []
    var createdEvents: [CardCalendarEvent] = []
    var shouldFailCreate = false
    var undoResult: CardCalendarUndoResult = .removed
    var removeCount = 0
    var createDelayNanoseconds: UInt64 = 0

    func authorizationStatus() -> CardCalendarAuthorization {
        lock.withLock { auth }
    }

    func requestAccess() async -> Bool {
        lock.withLock {
            requestCount += 1
            if grantOnRequest {
                auth = .authorized
                return true
            }
            auth = .denied
            return false
        }
    }

    func hasExisting(for event: CardCalendarEvent) async -> Bool {
        lock.withLock { existingURLs.contains(event.url.absoluteString.lowercased()) }
    }

    func create(_ event: CardCalendarEvent) async throws -> CardCalendarStamp {
        let delay = lock.withLock { createDelayNanoseconds }
        if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
        return try lock.withLock {
            if shouldFailCreate { throw CocoaError(.fileWriteUnknown) }
            createdEvents.append(event)
            existingURLs.insert(event.url.absoluteString.lowercased())
            return CardCalendarStamp(
                eventIdentifier: "evt-\(createdEvents.count)",
                title: event.title,
                startDate: event.start,
                endDate: event.end,
                notes: event.notes,
                location: nil,
                url: event.url
            )
        }
    }

    func removeIfUnmodified(_ stamp: CardCalendarStamp) async -> CardCalendarUndoResult {
        lock.withLock {
            removeCount += 1
            if undoResult == .removed, let url = stamp.url {
                existingURLs.remove(url.absoluteString.lowercased())
            }
            return undoResult
        }
    }
}

@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async {
    for _ in 0..<200 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@Suite("CardFollowThrough")
struct CardFollowThroughTests {
    @Test func calendarEventExtractsReservationAndSkipsScheduleEmailPurchase() {
        let ref = "abcdef012345"
        let res = CardCalendarEvent(
            format: .reservation,
            values: ["Bistro Alma", "2026-07-15T19:30+01:00", "2"],
            reference: ref,
            target: .bot("trips")
        )
        #expect(res != nil)
        #expect(res?.title == "Bistro Alma")
        #expect(res?.notes == "2 guests")
        #expect(res?.url.absoluteString == "hermie-work://card/abcdef012345?bot=trips")
        #expect(res.flatMap { CardCalendarEvent.reference(from: $0.url) } == ref)
        #expect(res.flatMap { CardCalendarEvent.target(from: $0.url) } == .bot("trips"))
        let regularURL = CardCalendarEvent.url(for: ref, target: .chat("s-2", root: "s-1"))!
        #expect(CardCalendarEvent.reference(from: regularURL) == ref)
        #expect(CardCalendarEvent.target(from: regularURL) == .chat("s-2", root: "s-1"))
        #expect(CardCalendarEvent.reference(from: URL(string: "hermie-work://card/\(ref)")!) == ref)
        #expect(CardCalendarEvent.target(from: URL(string: "hermie-work://card/\(ref)")!) == nil)
        #expect(CardCalendarEvent.reference(from: URL(string: "https://example.com/card/\(ref)")!) == nil)
        #expect(res.map { $0.end.timeIntervalSince($0.start) } == CardCalendarEvent.defaultReservationDuration)

        let solo = CardCalendarEvent(
            format: .reservation,
            values: ["Cafe Sol", "2026-07-15T12:00Z", "1"],
            reference: ref
        )
        #expect(solo?.notes == "1 guest")

        // Schedule cards are already added to the calendar when confirmed.
        #expect(CardCalendarEvent(format: .schedule, values: ["Sync", "2026-07-15T19:30Z", "30"], reference: ref) == nil)
        #expect(CardCalendarEvent(format: .email, values: ["a@b.com", "Hi", "Body"], reference: ref) == nil)
        #expect(CardCalendarEvent(format: .purchase, values: ["shop.example", "Book", "Home", "Visa 4242", "Final", "$10.00"], reference: ref) == nil)
        // Bad reference or invalid timestamp yields nil.
        #expect(CardCalendarEvent(format: .reservation, values: ["Bistro", "2026-07-15T19:30Z", "2"], reference: "not-hex") == nil)
        #expect(CardCalendarEvent(format: .reservation, values: ["Bistro", "tomorrow night", "2"], reference: ref) == nil)
    }

    @Test func stampDetectsEditsInCalendar() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let end = start.addingTimeInterval(5400)
        let modified = Date(timeIntervalSince1970: 1_800_000_010)
        let url = URL(string: "hermie-work://card/abcdef012345")!
        let original = CardCalendarStamp(
            eventIdentifier: "e1",
            title: "Bistro Alma",
            startDate: start,
            endDate: end,
            notes: "2 guests",
            location: nil,
            url: url,
            isAllDay: false,
            alarmOffsets: [-900],
            hasRecurrence: false,
            hasAttendees: false,
            lastModifiedDate: modified
        )
        #expect(original.matches(original))

        let renamed = CardCalendarStamp(eventIdentifier: "e1", title: "Bistro Alma Patio", startDate: start, endDate: end, notes: "2 guests", location: nil, url: url, alarmOffsets: [-900], lastModifiedDate: modified)
        #expect(!original.matches(renamed))

        let moved = CardCalendarStamp(eventIdentifier: "e1", title: "Bistro Alma", startDate: start.addingTimeInterval(300), endDate: end.addingTimeInterval(300), notes: "2 guests", location: nil, url: url, alarmOffsets: [-900], lastModifiedDate: modified)
        #expect(!original.matches(moved))

        let addedLocation = CardCalendarStamp(eventIdentifier: "e1", title: "Bistro Alma", startDate: start, endDate: end, notes: "2 guests", location: "Lisbon", url: url, alarmOffsets: [-900], lastModifiedDate: modified)
        #expect(!original.matches(addedLocation))

        let addedAlarm = CardCalendarStamp(eventIdentifier: "e1", title: "Bistro Alma", startDate: start, endDate: end, notes: "2 guests", location: nil, url: url, alarmOffsets: [-900, -3600], lastModifiedDate: modified)
        #expect(!original.matches(addedAlarm))

        let madeAllDay = CardCalendarStamp(eventIdentifier: "e1", title: "Bistro Alma", startDate: start, endDate: end, notes: "2 guests", location: nil, url: url, isAllDay: true, alarmOffsets: [-900], lastModifiedDate: modified)
        #expect(!original.matches(madeAllDay))

        let laterMod = CardCalendarStamp(eventIdentifier: "e1", title: "Bistro Alma", startDate: start, endDate: end, notes: "2 guests", location: nil, url: url, alarmOffsets: [-900], lastModifiedDate: modified.addingTimeInterval(15))
        #expect(!original.matches(laterMod))
    }

    @Test @MainActor func passiveProbeNeverPromptsAndDetectsCrossDeviceExistingEvent() async {
        let backend = MockCalendarBackend()
        let store = CardCalendarStore(backend: backend)
        let event = CardCalendarEvent(format: .reservation, values: ["Bistro", "2026-07-15T19:30Z", "2"], reference: "112233445566")!

        // Not determined: passive probe must not ask OS permission.
        backend.auth = .notDetermined
        backend.existingURLs.insert(event.url.absoluteString)
        store.probe(event, scope: "bot-a")
        try? await Task.sleep(for: .milliseconds(30))
        #expect(backend.requestCount == 0)
        #expect(store.state(for: event.reference, scope: "bot-a") == .ready)

        // Authorized: passive probe detects synced event and marks In Calendar.
        backend.auth = .authorized
        store.probe(event, scope: "bot-a")
        await waitUntil { store.state(for: event.reference, scope: "bot-a") == .alreadyInCalendar }
        #expect(store.state(for: event.reference, scope: "bot-a") == .alreadyInCalendar)
        #expect(backend.createdEvents.isEmpty)

        // External deletion in Calendar clears In Calendar back to Ready on foreground refresh.
        backend.existingURLs.remove(event.url.absoluteString)
        store.probe(event, scope: "bot-a", refresh: true)
        await waitUntil { store.state(for: event.reference, scope: "bot-a") == .ready }
        #expect(store.state(for: event.reference, scope: "bot-a") == .ready)
    }

    @Test @MainActor func addRequestsAccessDeduplicatesAndSupportsSafeUndo() async {
        let backend = MockCalendarBackend()
        let store = CardCalendarStore(backend: backend)
        let event = CardCalendarEvent(format: .reservation, values: ["Bistro", "2026-07-15T19:30Z", "2"], reference: "abcdef123456")!

        // Denied permission shows friendly failure and creates nothing.
        backend.auth = .notDetermined
        backend.grantOnRequest = false
        store.add(event, scope: "bot-a")
        await waitUntil {
            if case .failed = store.state(for: event.reference, scope: "bot-a") { return true }
            return false
        }
        #expect(backend.requestCount == 1)
        #expect(backend.createdEvents.isEmpty)

        // Grant permission and retry: creates once, offers Undo.
        backend.auth = .notDetermined
        backend.grantOnRequest = true
        store.add(event, scope: "bot-a")
        await waitUntil { store.state(for: event.reference, scope: "bot-a") == .added(canUndo: true) }
        #expect(backend.createdEvents.count == 1)

        // Undo unmodified event removes it and restores Ready.
        backend.undoResult = .removed
        store.undo(reference: event.reference, scope: "bot-a")
        await waitUntil { store.state(for: event.reference, scope: "bot-a") == .ready }
        #expect(backend.removeCount == 1)

        // Failed undo retains the stamp so Try again (`retryOrAdd`) retries removal instead of calling add.
        store.add(event, scope: "bot-a")
        await waitUntil { store.state(for: event.reference, scope: "bot-a") == .added(canUndo: true) }
        let createsBeforeRetry = backend.createdEvents.count
        backend.undoResult = .failed("Allow Calendar access in Settings.")
        store.undo(reference: event.reference, scope: "bot-a")
        await waitUntil {
            store.state(for: event.reference, scope: "bot-a") == .failed("Allow Calendar access in Settings.")
        }
        backend.undoResult = .removed
        store.retryOrAdd(event, scope: "bot-a")
        await waitUntil { store.state(for: event.reference, scope: "bot-a") == .ready }
        #expect(backend.createdEvents.count == createsBeforeRetry)
        #expect(backend.removeCount == 3)

        // Re-add, then simulate external edit in Calendar: Undo refuses deletion and keeps In Calendar.
        store.add(event, scope: "bot-a")
        await waitUntil { store.state(for: event.reference, scope: "bot-a") == .added(canUndo: true) }
        backend.undoResult = .edited
        store.undo(reference: event.reference, scope: "bot-a")
        await waitUntil { store.state(for: event.reference, scope: "bot-a") == .added(canUndo: false) }
        #expect(store.state(for: event.reference, scope: "bot-a") == .added(canUndo: false))
    }

    @Test @MainActor func addDeduplicatesAcrossDevicesAndScopesAndConcurrentTaps() async {
        let backend = MockCalendarBackend()
        backend.auth = .authorized
        backend.createDelayNanoseconds = 30_000_000
        let store = CardCalendarStore(backend: backend)
        let event = CardCalendarEvent(format: .reservation, values: ["Bistro", "2026-07-15T19:30Z", "2"], reference: "001122334455")!

        // Concurrent double-tap creates only one event.
        store.add(event, scope: "bot-a")
        store.add(event, scope: "bot-a")
        await waitUntil { store.state(for: event.reference, scope: "bot-a") == .added(canUndo: true) }
        #expect(backend.createdEvents.count == 1)

        // Different scope starts at .ready (scope isolation), and tapping finds the existing Calendar event instead of duplicating.
        #expect(store.state(for: event.reference, scope: "bot-b") == .ready)
        store.add(event, scope: "bot-b")
        await waitUntil { store.state(for: event.reference, scope: "bot-b") == .alreadyInCalendar }
        #expect(backend.createdEvents.count == 1)

        // Reset clears in-memory state cleanly.
        store.reset()
        #expect(store.state(for: event.reference, scope: "bot-a") == .ready)
    }

    @Test func spaceDetailsAndMatchingPanelAreStrict() throws {
        let ref = "a1b2c3d4e5f6"
        let order = CardSpaceDetails(
            format: .purchase,
            values: ["Field Goods (field.example)", "Blue Kettle", "Home", "Visa •••• 4242", "30-day return", "$48.00"],
            reference: ref
        )
        #expect(order != nil)
        #expect(order?.filename == "hermie-card-a1b2c3d4e5f6.html")
        #expect(order?.format == "order")
        #expect(order?.rows.count == 6)

        let res = CardSpaceDetails(format: .reservation, values: ["Bistro Alma", "2026-07-15T19:30Z", "2"], reference: ref)
        #expect(res != nil)
        #expect(res?.format == "reservation")
        #expect(res?.rows.count == 3)

        // Email and schedule do not offer Keep in Spaces.
        #expect(CardSpaceDetails(format: .email, values: ["a@b.com", "Sub", "Msg"], reference: ref) == nil)
        #expect(CardSpaceDetails(format: .schedule, values: ["Meet", "2026-07-15T19:30Z", "30"], reference: ref) == nil)

        // Exact lastPathComponent match, never a loose suffix match.
        let decoy = try #require(SpacePanel(botID: "b", path: "other-hermie-card-\(ref).html", title: "Decoy", saved: .now))
        let nested = try #require(SpacePanel(botID: "b", path: "cards/hermie-card-\(ref).html", title: "Order", saved: .now))
        #expect(CardSpaceDetails.matchingPanel(for: ref, in: [decoy]) == nil)
        #expect(CardSpaceDetails.matchingPanel(for: ref, in: [decoy, nested])?.path == "cards/hermie-card-\(ref).html")

        // Card reference extraction survives very long titles (>250 chars) and ignores ordinary Space requests.
        let longTitle = String(repeating: "Long Merchant Name ", count: 20)
        let prompt = SpaceRequest.keepCard(reference: ref, format: "order", title: longTitle, details: [("Total", "$10.00")])
        #expect(CardSpaceDetails.cardReference(in: prompt) == ref)

        let ordinary = SpaceRequest.build.message("Compare this with hermie-card-\(ref).html from earlier")
        #expect(CardSpaceDetails.cardReference(in: ordinary) == nil)
    }
}
