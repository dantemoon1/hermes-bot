import AlarmKit
import EventKit
import SwiftUI

private struct OutingMetadata: AlarmMetadata {}

@MainActor
enum OutingAlarm {
    /// A timer can have a fractional start second. Match the same local
    /// UUID and deadline even if the service rounded to a whole second.
    static func matches(_ alarm: Alarm, id: UUID, date: Date) -> Bool {
        guard alarm.id == id, case let .fixed(fire) = alarm.schedule else { return false }
        return abs(fire.timeIntervalSince(date)) < 1
    }

    static func undo(id: UUID, date: Date) -> Bool {
        let manager = AlarmManager.shared
        guard manager.authorizationState == .authorized, date > .now,
              let alarm = try? manager.alarms.first(where: { $0.id == id }),
              matches(alarm, id: id, date: date), alarm.state == .scheduled else { return false }
        do {
            try manager.cancel(id: id)
            return true
        } catch { return false }
    }
}

extension OutingRequest {
    /// Timers use an alert at the deadline and a live in-chat countdown.
    /// AlarmKit countdown mode requires a separate Live Activity extension.
    func schedule(_ date: Date, timer: Int?) async {
        guard date > .now, reserve() else { return }
        if sample {
            state = .scheduled(date, timer: timer, canceled: false)
            return
        }
        let manager = AlarmManager.shared
        let alert = AlarmPresentation.Alert(title: timer == nil ? "Alarm" : "Timer")
        let attributes = AlarmAttributes<OutingMetadata>(presentation: .init(alert: alert), tintColor: .blue)
        let configuration = AlarmManager.AlarmConfiguration.alarm(schedule: .fixed(date), attributes: attributes)
        do {
            let result = try await manager.schedule(id: id, configuration: configuration)
            guard OutingAlarm.matches(result, id: id, date: date) else {
                throw CocoaError(.coderInvalidValue)
            }
        } catch AlarmManager.AlarmError.maximumLimitReached {
            if active { state = .message("The alarm limit is full. Remove an alarm or timer first.") }
            return
        } catch {
            guard active else { return }
            guard let alarms = try? manager.alarms, alarms.contains(where: { OutingAlarm.matches($0, id: id, date: date) }) else {
                state = .message("I couldn’t confirm the alert. It may still sound.")
                return
            }
        }
        guard active else { return }
        state = .scheduled(date, timer: timer, canceled: false)
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.monitorAlarm(date, timer: timer) }
            group.addTask { await self.monitorPermission() }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private func monitorAlarm(_ date: Date, timer: Int?) async {
        for await alarms in AlarmManager.shared.alarmUpdates {
            guard !Task.isCancelled else { return }
            if !alarms.contains(where: { OutingAlarm.matches($0, id: id, date: date) }) {
                if date > .now {
                    state = .closed(timer == nil ? "Alarm no longer scheduled" : "Timer no longer running")
                }
                return
            }
        }
    }

    private func monitorPermission() async {
        for await authorization in AlarmManager.shared.authorizationUpdates {
            guard !Task.isCancelled else { return }
            if authorization != .authorized {
                state = .message(OutingAccess.alarms.denial)
                return
            }
        }
    }
}

enum OutingReminder {
    /// No token leaves this request. Refuse Undo if the user edited, moved
    /// or completed the reminder or changed its region or trigger.
    struct Stamp: Equatable {
        let id: String
        let list: String
        let title: String
        let created: Date
        let modified: Date
        let name: String
        let latitude: Double
        let longitude: Double
        let radius: Double
        let leaving: Bool

        init?(_ item: EKReminder) {
            guard let calendar = item.calendar, calendar.allowsContentModifications,
                  !item.calendarItemIdentifier.isEmpty, let title = item.title, let created = item.creationDate,
                  let modified = item.lastModifiedDate, !item.isCompleted, item.completionDate == nil,
                  !item.hasNotes, !item.hasRecurrenceRules, item.priority == 0, !item.hasAttendees,
                  item.url == nil, item.dueDateComponents == nil, item.startDateComponents == nil,
                  let alarms = item.alarms, alarms.count == 1, let alarm = alarms.first,
                  alarm.proximity == .enter || alarm.proximity == .leave,
                  let location = alarm.structuredLocation, let name = location.title,
                  let point = location.geoLocation?.coordinate, CLLocationCoordinate2DIsValid(point) else { return nil }
            id = item.calendarItemIdentifier
            list = calendar.calendarIdentifier
            self.title = title
            self.created = created
            self.modified = modified
            self.name = name
            latitude = point.latitude
            longitude = point.longitude
            radius = location.radius
            leaving = alarm.proximity == .leave
        }
    }

    enum Result { case saved(Stamp), unavailable, uncertain }

    @concurrent
    static func add(title: String, name: String, coordinate: CLLocationCoordinate2D, leaving: Bool,
                    valid: @escaping @MainActor () -> Bool) async -> Result {
        guard await valid(), !Task.isCancelled, EKEventStore.authorizationStatus(for: .reminder) == .fullAccess,
              CLLocationCoordinate2DIsValid(coordinate) else { return .unavailable }
        let store = EKEventStore()
        guard let list = store.defaultCalendarForNewReminders(), list.allowsContentModifications else { return .unavailable }
        let item = EKReminder(eventStore: store)
        item.calendar = list
        item.title = title
        let location = EKStructuredLocation(title: name)
        location.geoLocation = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let alarm = EKAlarm(relativeOffset: 0)
        alarm.structuredLocation = location
        alarm.proximity = leaving ? .leave : .enter
        item.addAlarm(alarm)
        guard await valid(), !Task.isCancelled, EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
        else { return .unavailable }
        do { try store.save(item, commit: true) }
        catch { return .uncertain }
        guard item.refresh(), let stamp = Stamp(item), stamp.list == list.calendarIdentifier, stamp.title == title,
              stamp.leaving == leaving, stamp.name == name,
              abs(stamp.latitude - coordinate.latitude) < 0.00001,
              abs(stamp.longitude - coordinate.longitude) < 0.00001 else { return .uncertain }
        return .saved(stamp)
    }

    @concurrent
    static func undo(_ stamp: Stamp, valid: @escaping @MainActor () -> Bool) async -> Bool {
        guard await valid(), !Task.isCancelled, EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return false }
        let store = EKEventStore()
        guard let item = store.calendarItem(withIdentifier: stamp.id) as? EKReminder, item.refresh(),
              Stamp(item) == stamp, await valid(), !Task.isCancelled,
              EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return false }
        do {
            try store.remove(item, commit: true)
            return true
        } catch { return false }
    }
}
