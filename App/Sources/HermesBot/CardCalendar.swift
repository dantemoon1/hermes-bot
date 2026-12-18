@preconcurrency import EventKit
import Foundation
import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

struct EventKitCardCalendarBackend: CardCalendarBackend {
    private static let matchWindow: TimeInterval = 24 * 60 * 60

    private static var hasUsageDescription: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NSCalendarsFullAccessUsageDescription") != nil
    }

    func authorizationStatus() -> CardCalendarAuthorization {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            return .authorized
        case .notDetermined:
            return Self.hasUsageDescription ? .notDetermined : .denied
        default:
            return .denied
        }
    }

    func requestAccess() async -> Bool {
        guard Self.hasUsageDescription else { return false }
        let store = EKEventStore()
        return (try? await store.requestFullAccessToEvents()) ?? false
    }

    func hasExisting(for event: CardCalendarEvent) async -> Bool {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return false }
        return await Task.detached(priority: .userInitiated) {
            let store = EKEventStore()
            let predicate = store.predicateForEvents(
                withStart: event.start.addingTimeInterval(-Self.matchWindow),
                end: event.start.addingTimeInterval(Self.matchWindow),
                calendars: nil
            )
            let targetTitle = event.title.trimmingCharacters(in: .whitespacesAndNewlines)
            for existing in store.events(matching: predicate) {
                if let url = existing.url, CardCalendarEvent.reference(from: url) == event.reference {
                    return true
                }
                let existingTitle = (existing.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !existingTitle.isEmpty,
                   existingTitle.caseInsensitiveCompare(targetTitle) == .orderedSame,
                   let startDate = existing.startDate,
                   abs(startDate.timeIntervalSince(event.start)) < 60 {
                    return true
                }
            }
            return false
        }.value
    }

    func create(_ event: CardCalendarEvent) async throws -> CardCalendarStamp {
        try await Task.detached(priority: .userInitiated) {
            let store = EKEventStore()
            guard let calendar = Self.writableCalendar(in: store) else {
                throw CocoaError(.fileWriteNoPermission)
            }
            let ek = EKEvent(eventStore: store)
            ek.calendar = calendar
            ek.title = event.title
            ek.startDate = event.start
            ek.endDate = event.end
            ek.timeZone = event.timeZone
            ek.notes = event.notes
            ek.url = event.url
            try store.save(ek, span: .thisEvent, commit: true)
            guard let identifier = ek.eventIdentifier else {
                throw CocoaError(.fileWriteUnknown)
            }
            let saved = store.event(withIdentifier: identifier) ?? ek
            return Self.makeStamp(
                for: saved,
                identifier: identifier,
                fallbackTitle: event.title,
                fallbackStart: event.start,
                fallbackEnd: event.end
            )
        }.value
    }

    func removeIfUnmodified(_ stamp: CardCalendarStamp) async -> CardCalendarUndoResult {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
            return .failed("Allow Calendar access in System Settings.")
        }
        return await Task.detached(priority: .userInitiated) {
            let store = EKEventStore()
            guard let ek = store.event(withIdentifier: stamp.eventIdentifier) else {
                return .alreadyRemoved
            }
            let current = Self.makeStamp(for: ek, identifier: stamp.eventIdentifier)
            guard stamp.matches(current) else {
                return .edited
            }
            do {
                try store.remove(ek, span: .thisEvent, commit: true)
                return .removed
            } catch {
                return .failed("Couldn’t undo in Calendar.")
            }
        }.value
    }

    private static func makeStamp(
        for ek: EKEvent,
        identifier: String,
        fallbackTitle: String = "",
        fallbackStart: Date = .distantPast,
        fallbackEnd: Date = .distantPast
    ) -> CardCalendarStamp {
        let alarmOffsets: [TimeInterval] = (ek.alarms ?? []).map { alarm in
            if let absolute = alarm.absoluteDate {
                return absolute.timeIntervalSince(ek.startDate ?? fallbackStart)
            }
            return alarm.relativeOffset
        }
        return CardCalendarStamp(
            eventIdentifier: identifier,
            title: ek.title ?? fallbackTitle,
            startDate: ek.startDate ?? fallbackStart,
            endDate: ek.endDate ?? fallbackEnd,
            notes: ek.notes,
            location: ek.location,
            url: ek.url,
            isAllDay: ek.isAllDay,
            alarmOffsets: alarmOffsets,
            hasRecurrence: ek.hasRecurrenceRules,
            hasAttendees: ek.hasAttendees,
            lastModifiedDate: ek.lastModifiedDate
        )
    }

    private static func writableCalendar(in store: EKEventStore) -> EKCalendar? {
        if let fallback = store.defaultCalendarForNewEvents, fallback.allowsContentModifications {
            return fallback
        }
        return store.calendars(for: .event).first(where: \.allowsContentModifications)
    }
}

enum CardCalendar {
    @MainActor static let shared = CardCalendarStore(backend: EventKitCardCalendarBackend())
}

/// Renders an interactive action card on Mac and wires confirmed follow-through (Calendar + Spaces).
struct MacActionCardBlock: View {
    let format: ReplyPresentation
    let proposal: ReplyActions.Proposal
    let requested: Bool
    let itemID: TranscriptItem.ID
    let blockID: Int
    let target: ChatTarget
    let chat: ChatModel
    let roster: RosterModel
    let theme: Theme
    @Environment(\.openSpaces) private var openSpaces
    @Environment(\.controlActiveState) private var activeState

    private struct ProbeKey: Equatable {
        let reference: String?
        let active: Bool
    }

    var body: some View {
        let status: ActionStatus? = requested
            ? chat.replyActions.status(proposal, waiting: chat.questions.isWaiting)
            : nil
        let pushTarget: PushTarget? = switch target.kind {
        case .bot(let bot): .bot(bot.id)
        case .regular(let regular): .chat(regular.id, root: regular.lineageRootID)
        case .draft: nil
        }
        let calendarEvent = status == .confirmed ? CardCalendarEvent(proposal: proposal, target: pushTarget) : nil
        let followThrough = status == .confirmed ? makeFollowThrough(calendarEvent: calendarEvent) : nil
        ReplyActionView(
            format: format,
            values: proposal.values,
            status: status,
            wallet: format == .purchase && !requested
                ? roster.walletAccess(for: target, chat: chat, order: proposal) : nil,
            updated: proposal.origin != "\(itemID)/\(blockID)",
            enabled: (requested || proposal.canSend) && !chat.isWorking && !chat.questions.isWaiting,
            theme: theme,
            followThrough: followThrough
        ) { check in
            chat.replyActions.submit(proposal, chat: chat, target: target, roster: roster, check: check)
        }
        .id(proposal.origin)
        .measureReply(.card(format))
        .onScrollVisibilityChange(threshold: 0.35) {
            chat.replyActions.visibility(itemID, block: blockID, visible: $0)
        }
        .onDisappear { chat.replyActions.visibility(itemID, block: blockID, visible: false) }
        .task(id: ProbeKey(reference: calendarEvent?.reference, active: activeState == .key)) {
            guard activeState == .key, let calendarEvent else { return }
            CardCalendar.shared.probe(calendarEvent, scope: target.id, refresh: true)
        }
    }

    private func makeFollowThrough(calendarEvent: CardCalendarEvent?) -> ReplyFollowThrough? {
        let calendar = CardCalendar.shared
        let scope = target.id
        let calendarState: ReplyFollowThrough.CalendarState? = calendarEvent.map {
            calendar.state(for: $0.reference, scope: scope)
        }
        let onAdd: (() -> Void)? = calendarEvent.map { event in
            { calendar.retryOrAdd(event, scope: scope) }
        }
        let onUndo: (() -> Void)? = calendarEvent.map { event in
            { calendar.undo(reference: event.reference, scope: scope) }
        }

        var spaceState: ReplyFollowThrough.SpaceState?
        var onKeepInSpaces: (() -> Void)?
        var onOpenSpace: (() -> Void)?

        if let bot = target.bot, !roster.cannotEditBots,
           let details = CardSpaceDetails(proposal: proposal) {
            let currentBot = roster.bots.first(where: { $0.id == bot.id }) ?? bot
            if let existing = CardSpaceDetails.matchingPanel(for: details.reference, in: currentBot.spacePanels) {
                spaceState = .saved
                onOpenSpace = { openSpaces(existing) }
            } else if chat.isBuildingCardSpace(details.reference) {
                spaceState = .building
            } else {
                spaceState = .ready
                if chat.canSendSpace {
                    onKeepInSpaces = {
                        _ = chat.sendSpace(details.requestMessage(), creating: true, to: currentBot, through: roster)
                    }
                }
            }
        }

        let result = ReplyFollowThrough(
            calendar: calendarState,
            onAddToCalendar: onAdd,
            onUndoCalendar: onUndo,
            space: spaceState,
            onKeepInSpaces: onKeepInSpaces,
            onOpenSpace: onOpenSpace
        )
        return result.hasContent ? result : nil
    }
}
