import AlarmKit
import HermesBotCore
import CoreLocation
import EventKit
import Observation
import UIKit

enum OutingAccess: String {
    case location = "Location"
    case alarms = "Alarms"

    var title: String { self == .location ? "Location" : "Alarms & Timers" }
    var denial: String { self == .location ? "Location access is off for Hermie." : "Alarm access is off for Hermie." }
}

extension OutingIntent {
    var access: OutingAccess? {
        switch self {
        case .timer, .alarm: .alarms
        case .nearby(_, .here), .destination(_, _, true): .location
        case .reminder(_, let place, _) where place.lowercased() == "here": .location
        default: nil
        }
    }

    var source: String? {
        switch self {
        case .nearby(_, .meeting): "calendar"
        case .reminder: "reminders"
        default: nil
        }
    }
}

@MainActor @Observable
final class OutingCenter {
    let sample: Bool
    var valid: @MainActor () -> Bool = { false }
    weak var sources: DeviceConnections?
    var scope = "" {
        didSet {
            guard scope != oldValue else { return }
            cancelAll()
            locationEnabled = false
            alarmsEnabled = false
        }
    }
    private(set) var locationEnabled = false
    private(set) var alarmsEnabled = false
    private(set) var locationDenied = false
    fileprivate var restricted = false
    private(set) var alarmsDenied = false
    @ObservationIgnored private lazy var authorization = CLLocationManager()
    private var generation = 0
    private var revisions: [OutingAccess: Int] = [:]
    private var requests: [OutingRequest] = []

    init(sample: Bool) { self.sample = sample }

    static func matches(_ words: String) -> Bool { OutingIntent.parse(words) != nil }

    static func matchesClock(_ words: String) -> Bool {
        switch OutingIntent.parse(words) {
        case .timer, .alarm, .clarifyTime: return true
        default: return false
        }
    }

    func begin(_ words: String, advice: CoffeeAdvice? = nil) -> OutingRequest {
        var coffee: CoffeeSearch?
        let intent = OutingIntent.parse(words, coffee: &coffee)
        let request = OutingRequest(center: self, intent: intent)
        guard intent != nil, valid(), sample || !scope.isEmpty else { return request }
        request.coffee = coffee
        if coffee?.usesBot == true && !sample { request.advice = advice }
        requests.append(request)
        request.prepare()
        return request
    }

    func cancelAll() {
        generation += 1
        for request in requests { request.cancel() }
        requests.removeAll()
    }

    private func key(_ access: OutingAccess) -> String { "outings.\(scope).\(access.rawValue)" }

    func refresh() {
        guard !sample, !scope.isEmpty else {
            for request in requests { request.recheck() }
            return
        }
        let location = authorization.authorizationStatus
        let alarms = AlarmManager.shared.authorizationState
        restricted = location == .restricted
        locationDenied = location == .denied || restricted
        alarmsDenied = alarms == .denied
        locationEnabled = location.allowed && UserDefaults.standard.bool(forKey: key(.location))
        alarmsEnabled = alarms == .authorized && UserDefaults.standard.bool(forKey: key(.alarms))
        for request in requests { request.recheck() }
    }

    func setLocation(_ enabled: Bool) async { await set(.location, enabled) }
    func setAlarms(_ enabled: Bool) async { await set(.alarms, enabled) }

    private func set(_ access: OutingAccess, _ enabled: Bool) async {
        guard valid(), sample || !scope.isEmpty else { return }
        revisions[access, default: 0] += 1
        let version = revisions[access], current = generation
        if enabled && !sample {
            switch access {
            case .location:
                if authorization.authorizationStatus == .notDetermined {
                    _ = await OutingLocation().read(authorizeOnly: true)
                }
            case .alarms:
                if AlarmManager.shared.authorizationState == .notDetermined {
                    _ = try? await AlarmManager.shared.requestAuthorization()
                }
            }
        }
        guard !Task.isCancelled, version == revisions[access], current == generation, valid() else { return }
        if sample {
            if access == .location { locationEnabled = enabled }
            else { alarmsEnabled = enabled }
        } else {
            UserDefaults.standard.set(enabled, forKey: key(access))
            refresh()
        }
        if !enabled {
            for request in requests where request.intent?.access == access { request.cancel() }
        }
    }

    func allows(_ access: OutingAccess) -> Bool {
        switch access {
        case .location:
            locationEnabled && (sample || authorization.authorizationStatus.allowed)
        case .alarms:
            alarmsEnabled && (sample || AlarmManager.shared.authorizationState == .authorized)
        }
    }

    func allowsSource(_ source: String?) -> Bool {
        guard let source else { return true }
        guard let sources, let kind = DeviceConnections.Source(rawValue: source) else { return sample }
        return sources.access(kind) == .connected &&
            (sample || EKEventStore.authorizationStatus(for: kind == .calendar ? .event : .reminder) == .fullAccess)
    }
}

/// Each object belongs to one fresh submission. It is never decoded, retried,
/// or recreated from chat history. The ID is also its single AlarmKit ID.
@MainActor @Observable
final class OutingRequest: Identifiable {
    enum State {
        case connect(DeviceConnections.Source, DeviceConnections)
        case ask(OutingAccess), denied(OutingAccess), loading, message(String), closed(String)
        case places(OutingPlaces)
        case scheduled(Date, timer: Int?, canceled: Bool)
        case saved(String, OutingReminder.Stamp?, removed: Bool)
    }

    let id = UUID()
    let sample: Bool
    let intent: OutingIntent?
    private let fire: Date?
    private let zone = TimeZone.current
    private weak var center: OutingCenter?
    var state: State = .closed("Request closed")
    var note: String?
    var coffee: CoffeeSearch?
    @ObservationIgnored var advice: CoffeeAdvice?
    private var operation: Task<Void, Never>?
    @ObservationIgnored var cancelMapping: (() -> Void)?
    private var submitted = false

    fileprivate init(center: OutingCenter, intent: OutingIntent?) {
        self.center = center
        self.sample = center.sample
        self.intent = intent
        fire = intent?.alarmDate(now: .now, calendar: .current)
    }

    var active: Bool {
        guard !Task.isCancelled, let center, center.valid(), let intent,
              center.allowsSource(intent.source) else { return false }
        return intent.access.map(center.allows) ?? true
    }

    fileprivate func prepare() {
        guard let intent, let center else { return }
        if let source = intent.source, !center.allowsSource(source) {
            guard let sources = center.sources, let kind = DeviceConnections.Source(rawValue: source) else {
                state = .closed("Connection unavailable")
                return
            }
            state = .connect(kind, sources)
        } else if case .clarifyTime = intent {
            state = .message("What time? Include AM or PM, like 7:30 AM.")
        } else if case .alarm = intent, fire == nil {
            state = .message("I can’t set an alarm for that time. Pick another time.")
        } else if intent.access == .location && center.restricted {
            state = .message("Location access is restricted on this \(Device.name).")
        } else if let access = intent.access, !center.allows(access) {
            let denied = access == .location ? center.locationDenied : center.alarmsDenied
            state = denied ? .denied(access) : .ask(access)
        } else {
            start()
        }
    }

    func connectSource() {
        guard case let .connect(kind, sources) = state, let center, center.valid(), !submitted else { return }
        state = .loading
        operation = Task { [weak self] in
            await sources.connect(kind) { self?.center === center && center.valid() }
            guard let self, !Task.isCancelled, self.center === center, center.valid() else { return }
            self.prepare()
        }
    }

    func allow() {
        guard case .ask(let access) = state, let center, center.valid(), !submitted else { return }
        state = .loading
        operation = Task {
            guard !Task.isCancelled else { return }
            if access == .location { await center.setLocation(true) }
            else { await center.setAlarms(true) }
            guard !Task.isCancelled, center.valid() else { return }
            self.prepare()
        }
    }

    func decline() {
        switch state {
        case .connect(let kind, _):
            cancel()
            state = .closed("\(kind.rawValue.capitalized) not connected")
        case .ask(let access):
            cancel()
            state = .closed(access == .location ? "Location not shared" : "Alarms not enabled")
        case .places where !submitted:
            cancel()
            state = .closed("Reminder not added")
        default: break
        }
    }

    fileprivate func recheck() {
        switch state {
        case .loading, .ask, .connect, .denied, .message, .closed: break
        case .places(let places):
            if !active || !places.stillValid { cancel() }
        case .scheduled, .saved:
            if !active { cancel() }
        }
    }

    fileprivate func cancel() {
        advice = nil
        operation?.cancel()
        cancelMapping?()
        cancelMapping = nil
        operation = nil
        center = nil
        note = nil
        state = .closed("Request closed")
    }

    /// If access goes away during a read or a save, never leave a spinner
    /// waiting for a result the card can no longer receive.
    private func finishIfInterrupted() {
        if case .loading = state, !active { cancel() }
    }

    private func start() {
        guard active, let intent, !submitted else { return }
        state = .loading
        operation = Task {
            defer { self.finishIfInterrupted() }
            guard self.active else { return }
            switch intent {
            case .timer(let seconds):
                await self.schedule(.now.addingTimeInterval(Double(seconds)), timer: seconds)
            case .alarm:
                guard let fire = self.fire, self.zone == TimeZone.current, fire > .now else {
                    self.state = .message("Choose a new alarm time.")
                    return
                }
                await self.schedule(fire, timer: nil)
            default:
                await self.findPlaces(intent)
            }
        }
    }

    /// Reserve before the first suspension. A lost acknowledgement can never
    /// put a request back into a state from which it can write again.
    func reserve() -> Bool {
        guard !submitted, active else { return false }
        submitted = true
        state = .loading
        return true
    }

    func choose(_ places: OutingPlaces) {
        guard case .places(let shown) = state, shown === places, active else { return }
        guard places.stillValid else {
            cancel()
            state = .message("That location is out of date. Ask again or use a street address.")
            return
        }
        switch places.action {
        case .directions:
            note = places.open()
        case .search(let query):
            state = .loading
            let selected = places.selected
            operation = Task {
                defer { self.finishIfInterrupted() }
                await self.search(query, near: selected, meeting: places.meeting)
            }
        case .remind:
            guard case let .reminder(title, _, leaving) = intent, reserve() else { return }
            let place = places.selected
            operation = Task {
                defer { self.finishIfInterrupted() }
                guard self.active else { return }
                if self.sample {
                    self.state = .saved(place.name, nil, removed: false)
                    return
                }
                guard let item = place.item else { return }
                let result = await OutingReminder.add(title: title, name: place.name, coordinate: item.location.coordinate,
                                                      leaving: leaving, valid: { self.active && places.stillValid })
                guard self.active else { return }
                switch result {
                case .saved(let stamp): self.state = .saved(place.name, stamp, removed: false)
                case .unavailable: self.state = .message("Choose a writable default list in Reminders.")
                case .uncertain: self.state = .message("I couldn’t confirm the change. Check Reminders before adding it again.")
                }
            }
        }
    }

    func undo() {
        guard active else { return }
        switch state {
        case .scheduled(let date, let timer, false) where date > .now:
            guard sample || OutingAlarm.undo(id: id, date: date) else {
                note = timer == nil ? "Couldn’t cancel alarm." : "Couldn’t cancel timer."
                return
            }
            operation?.cancel()
            state = .scheduled(date, timer: timer, canceled: true)
            note = nil
        case .saved(let place, let stamp, false):
            state = .loading
            operation = Task {
                defer { self.finishIfInterrupted() }
                var removed = self.sample
                if !removed, let stamp {
                    removed = await OutingReminder.undo(stamp, valid: { self.active })
                }
                guard self.active else { return }
                self.state = removed ? .saved(place, nil, removed: true) : .message("Couldn’t undo. Check Reminders.")
            }
        default: break
        }
    }
}
