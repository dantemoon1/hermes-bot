import EventKit
import HermesBotCore
import MapKit
import Observation

@MainActor
struct OutingPlace {
    let name: String
    let address: String
    let item: MKMapItem?
    var fix: CLLocation?
    var travel: String?
    var walkMinutes: Int?
    var travelUnavailable = false

    init(_ name: String, _ address: String = "", item: MKMapItem? = nil, fix: CLLocation? = nil, travel: String? = nil) {
        self.name = name
        self.address = address
        self.item = item
        self.fix = fix
        self.travel = travel
    }

    // A location fix is an anchor for a reminder, never a business result.
    var detailItem: MKMapItem? { fix == nil ? item : nil }

    var approximate: Bool {
        guard let fix else { return false }
        return fix.horizontalAccuracy > 100 || CLLocationManager().accuracyAuthorization == .reducedAccuracy
    }

    var fresh: Bool { fix.map { OutingLocation.usable($0) } ?? true }
}

@MainActor @Observable
final class OutingPlaces {
    enum Action { case directions, search(String), remind }
    let header: String
    var pins: [OutingPlace]
    let origin: OutingPlace?
    let action: Action
    let meeting: Bool
    let mode: OutingIntent.Mode?
    var selection = 0
    var showingRoute = false
    var listFirst = false
    var explanation: String?
    var selected: OutingPlace { pins[selection] }

    init(_ header: String, pins: [OutingPlace], origin: OutingPlace? = nil, action: Action = .directions,
         meeting: Bool = false, mode: OutingIntent.Mode? = nil) {
        self.header = header
        self.pins = pins
        self.origin = origin
        self.action = action
        self.meeting = meeting
        self.mode = mode
    }

    var stillValid: Bool {
        guard case .remind = action, let fix = selected.fix else { return true }
        return OutingLocation.usable(fix, precise: true) && !selected.approximate
    }

    func open() -> String? {
        guard let destination = selected.item else {
            showingRoute.toggle()
            return nil
        }
        let transport = switch mode {
        case .walking: MKLaunchOptionsDirectionsModeWalking
        case .driving: MKLaunchOptionsDirectionsModeDriving
        case nil: MKLaunchOptionsDirectionsModeDefault
        }
        // For here and destination-only queries, Maps chooses the live origin.
        var stops = [destination]
        if let origin, origin.fix == nil, let source = origin.item { stops.insert(source, at: 0) }
        let opened = MKMapItem.openMaps(with: stops, launchOptions: [MKLaunchOptionsDirectionsModeKey: transport])
        return opened ? nil : "Couldn’t open Maps."
    }
}

private enum MeetingLocation {
    /// Select the next busy, timed event, never skip a missing address to
    /// silently use some later meeting. No titles, notes or attendees escape.
    @concurrent
    static func next() async -> CLLocationCoordinate2D? {
        guard !Task.isCancelled, EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        let store = EKEventStore()
        let now = Date.now
        let query = store.predicateForEvents(withStart: now, end: now.addingTimeInterval(7 * 86400), calendars: nil)
        let events = store.events(matching: query).filter { event in
            !event.isAllDay && event.startDate >= now && event.status != .canceled && event.availability != .free
                && event.attendees?.contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }) != true
        }.sorted { $0.startDate < $1.startDate }
        guard let first = events.first, events.dropFirst().first?.startDate != first.startDate,
              let coordinate = first.structuredLocation?.geoLocation?.coordinate,
              CLLocationCoordinate2DIsValid(coordinate) else { return nil }
        return coordinate
    }
}

extension OutingRequest {
    func findPlaces(_ intent: OutingIntent) async {
        if sample {
            let demo = Self.example(intent)
            demo.listFirst = coffee != nil && coffee != .nearby
            state = .places(demo)
            return
        }
        var here: OutingPlace?
        if intent.access == .location {
            let fix = await OutingLocation().read()
            guard active else { return }
            guard let fix, OutingLocation.usable(fix) else {
                state = .message("I couldn’t get a recent location. Try a place name or address.")
                return
            }
            here = OutingPlace("Current location", item: MKMapItem(location: fix, address: nil), fix: fix)
        }
        switch intent {
        case .nearby(let query, .here):
            if let here { await search(query, near: here, meeting: false) }
        case .nearby(let query, .meeting):
            let point = await MeetingLocation.next()
            guard active else { return }
            guard let point else {
                state = .message("I couldn’t pin your next meeting. Try a place name or address.")
                return
            }
            let location = CLLocation(latitude: point.latitude, longitude: point.longitude)
            await search(query, near: OutingPlace("Next meeting", item: MKMapItem(location: location, address: nil)), meeting: true)
        case .nearby(let query, .place(let name)):
            guard let anchors = await lookup(name) else { return }
            if anchors.count == 1 {
                await search(query, near: anchors[0], meeting: false)
            } else {
                state = .places(OutingPlaces("Which place?", pins: anchors, action: .search(query)))
            }
        case .destination(let place, let mode, _):
            guard let pins = await lookup(place) else { return }
            let results = OutingPlaces(here == nil ? "Destination" : "From your location", pins: pins, origin: here, mode: mode)
            state = .places(results)
            await estimates(results)
        case .reminder(_, let place, _):
            if let here {
                guard !here.approximate else {
                    state = .message("I need a more precise place for this reminder. Try a street address.")
                    return
                }
                state = .places(OutingPlaces("Location reminder", pins: [here], action: .remind))
            } else if ["home", "work", "school"].contains(place.lowercased()) {
                state = .message("Which address should I use? Include it in your reminder.")
            } else if let pins = await lookup(place) {
                state = .places(OutingPlaces("Location reminder", pins: pins, action: .remind))
            }
        default: break
        }
    }

    func search(_ query: String, near origin: OutingPlace, meeting: Bool) async {
        guard let candidates = await lookup(query, near: origin) else { return }
        let preference: CoffeePreference?
        switch coffee {
        case .filter(let direct): preference = direct
        case .recommend, .atmosphere: preference = await advice?()
        default: preference = nil
        }
        advice = nil
        guard active else { return }
        guard origin.fresh else {
            state = .message("Your location is out of date. Try searching again.")
            return
        }
        let picks = coffee.map { CoffeePicks(candidates, preference: preference, explicitFilter: !$0.usesBot) }
        let pins = picks?.places ?? candidates
        guard !pins.isEmpty else {
            state = .message("No places found. Try a more specific name or address.")
            return
        }
        let label = meeting ? "Near your next meeting" : origin.fix == nil ? "Near \(origin.name)"
            : origin.approximate ? "Near your approximate location" : "Near you"
        let results = OutingPlaces(label, pins: pins, origin: origin, meeting: meeting, mode: .walking)
        results.listFirst = picks != nil
        state = .places(results)
        await estimates(results)
        if active { results.explanation = picks?.reply(for: results.pins, atmosphere: coffee == .atmosphere) }
    }

    private func lookup(_ query: String, near origin: OutingPlace? = nil) async -> [OutingPlace]? {
        guard active, origin?.fresh != false else { return nil }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let location = origin?.item?.location {
            request.region = MKCoordinateRegion(center: location.coordinate, latitudinalMeters: 6000, longitudinalMeters: 6000)
            request.regionPriority = .required
            request.resultTypes = .pointOfInterest
        }
        let search = MKLocalSearch(request: request)
        do {
            cancelMapping = search.cancel
            defer { cancelMapping = nil }
            let response = try await search.start()
            guard active else { return nil }
            var items = response.mapItems.filter { CLLocationCoordinate2DIsValid($0.location.coordinate) }
            if let location = origin?.item?.location {
                items = items.filter { $0.location.distance(from: location) <= 3000 }
                    .sorted { $0.location.distance(from: location) < $1.location.distance(from: location) }
            }
            let pins = items.prefix(origin != nil && coffee != nil ? 24 : 3).compactMap { item -> OutingPlace? in
                guard let name = item.name, !name.isEmpty else { return nil }
                return OutingPlace(name, item.address?.shortAddress ?? item.address?.fullAddress ?? "", item: item)
            }
            if !pins.isEmpty { return pins }
            state = .message("No places found. Try a more specific name or address.")
        } catch {
            if active { state = .message("I couldn’t find that in Maps. Check the name or try again later.") }
        }
        return nil
    }

    private func estimates(_ results: OutingPlaces) async {
        guard let mode = results.mode, let origin = results.origin else { return }
        if origin.approximate {
            for index in results.pins.indices { results.pins[index].travelUnavailable = true }
            return
        }
        for index in results.pins.indices {
            guard active, origin.fresh, !origin.approximate else { return }
            let request = MKDirections.Request()
            request.source = origin.item
            request.destination = results.pins[index].item
            request.transportType = mode == .walking ? .walking : .automobile
            let directions = MKDirections(request: request)
            cancelMapping = directions.cancel
            let response = try? await directions.calculateETA()
            cancelMapping = nil
            guard active else { return }
            if let seconds = response?.expectedTravelTime, seconds.isFinite, (0...8640000).contains(seconds) {
                let minutes = max(1, Int(ceil(seconds / 60)))
                if mode == .walking { results.pins[index].walkMinutes = minutes }
                results.pins[index].travel = "\(minutes) min \(mode == .walking ? "walk" : "drive")"
            } else {
                results.pins[index].travelUnavailable = true
            }
        }
    }

    /// No MapKit objects (including Map views) or system stores in the demo.
    private static func example(_ intent: OutingIntent) -> OutingPlaces {
        switch intent {
        case .nearby(let query, let anchor):
            let coffee = query.lowercased().hasPrefix("coff") || query.lowercased().hasPrefix("caf")
            let pins = [OutingPlace(coffee ? "Café Amora" : "Alba · \(query)", "12 Rua do Jardim", travel: "4 min walk"),
                        OutingPlace(coffee ? "Pátio Coffee" : "Pátio · \(query)", "7 Rua das Nuvens", travel: "6 min walk"),
                        OutingPlace(coffee ? "Lume Café" : "Lume · \(query)", "24 Largo do Sol", travel: "9 min walk")]
            let header = switch anchor {
            case .here: "Near you"
            case .meeting: "Near Rossio Station · Next meeting"
            case .place(let name): "Near \(name)"
            }
            return OutingPlaces(header, pins: pins, origin: OutingPlace("Start"), mode: .walking)
        case .reminder(_, let place, _):
            let name = place.lowercased() == "here" ? "Current location" : place
            return OutingPlaces("Location reminder", pins: [OutingPlace(name, "8 Praça do Jardim")], action: .remind)
        case .destination(let name, let mode, let fromHere):
            let travel = mode == .walking ? "18 min walk" : "12 min drive"
            return OutingPlaces("Destination", pins: [OutingPlace(name, "Lisbon", travel: fromHere ? travel : nil)], mode: mode)
        default: preconditionFailure("Only place requests have pins")
        }
    }
}
