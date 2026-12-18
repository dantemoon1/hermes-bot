import SwiftUI
import Testing
@testable import HermesBotUI

struct ReplyActionFollowThroughTests {
    @Test func visibilityRequiresConfirmedStatusAndAtLeastOneState() {
        let calendarOnly = ReplyFollowThrough(calendar: .ready)
        let spaceOnly = ReplyFollowThrough(space: .ready)
        let both = ReplyFollowThrough(calendar: .added(canUndo: true), space: .saved)
        let empty = ReplyFollowThrough()

        #expect(calendarOnly.hasContent)
        #expect(spaceOnly.hasContent)
        #expect(both.hasContent)
        #expect(!empty.hasContent)

        // Confirmed shows when at least one follow-through state is present, and stays hidden when empty or nil.
        #expect(ReplyActionView.showsFollowThrough(status: .confirmed, followThrough: calendarOnly))
        #expect(ReplyActionView.showsFollowThrough(status: .confirmed, followThrough: spaceOnly))
        #expect(ReplyActionView.showsFollowThrough(status: .confirmed, followThrough: both))
        #expect(!ReplyActionView.showsFollowThrough(status: .confirmed, followThrough: empty))
        #expect(!ReplyActionView.showsFollowThrough(status: .confirmed, followThrough: nil))

        // Hidden on ready (nil), pending (working/checking), failed, changed, needsInput, and uncertain (unknown).
        let nonConfirmed: [ActionStatus?] = [nil, .working, .checking, .failed, .changed, .needsInput, .unknown]
        for status in nonConfirmed {
            #expect(!ReplyActionView.showsFollowThrough(status: status, followThrough: calendarOnly))
            #expect(!ReplyActionView.showsFollowThrough(status: status, followThrough: spaceOnly))
            #expect(!ReplyActionView.showsFollowThrough(status: status, followThrough: both))
            #expect(!calendarOnly.isVisible(for: status))
            #expect(!spaceOnly.isVisible(for: status))
            #expect(!both.isVisible(for: status))
        }
    }

    @Test func allCalendarAndSpaceStatesAreVisibleWhenConfirmed() {
        let calendarStates: [ReplyFollowThrough.CalendarState] = [
            .ready,
            .saving,
            .added(canUndo: true),
            .added(canUndo: false),
            .alreadyInCalendar,
            .failed("Calendar permission denied."),
        ]
        for state in calendarStates {
            let model = ReplyFollowThrough(calendar: state)
            #expect(model.isVisible(for: .confirmed))
            #expect(!model.isVisible(for: nil))
            #expect(!model.isVisible(for: .working))
            #expect(!model.isVisible(for: .failed))
            #expect(!model.isVisible(for: .unknown))
        }

        let spaceStates: [ReplyFollowThrough.SpaceState] = [.ready, .building, .saved]
        for state in spaceStates {
            let model = ReplyFollowThrough(space: state)
            #expect(model.isVisible(for: .confirmed))
            #expect(!model.isVisible(for: nil))
            #expect(!model.isVisible(for: .checking))
            #expect(!model.isVisible(for: .failed))
            #expect(!model.isVisible(for: .unknown))
        }
    }

    @Test @MainActor func replyActionViewKeepsDefaultInitAndAcceptsFollowThrough() {
        let theme = Theme(.light)
        let values = ["Bistro Sample", "2026-12-20T19:00:00Z", "2"]

        // Existing call-site signature (no followThrough argument) remains source-compatible.
        let legacy = ReplyActionView(
            format: .reservation,
            values: values,
            status: .confirmed,
            updated: false,
            enabled: true,
            theme: theme
        ) { _ in true }
        #expect(legacy.followThrough == nil)

        var added = 0
        var undone = 0
        var kept = 0
        var opened = 0
        let followThrough = ReplyFollowThrough(
            calendar: .ready,
            onAddToCalendar: { added += 1 },
            onUndoCalendar: { undone += 1 },
            space: .saved,
            onKeepInSpaces: { kept += 1 },
            onOpenSpace: { opened += 1 }
        )
        let view = ReplyActionView(
            format: .reservation,
            values: values,
            status: .confirmed,
            updated: false,
            enabled: true,
            theme: theme,
            followThrough: followThrough
        ) { _ in true }
        #expect(view.followThrough?.calendar == .ready)
        #expect(view.followThrough?.space == .saved)
        view.followThrough?.onAddToCalendar?()
        view.followThrough?.onUndoCalendar?()
        view.followThrough?.onKeepInSpaces?()
        view.followThrough?.onOpenSpace?()
        #expect(added == 1)
        #expect(undone == 1)
        #expect(kept == 1)
        #expect(opened == 1)
    }
}
