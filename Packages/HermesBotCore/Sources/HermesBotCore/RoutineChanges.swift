import Foundation
import HermesBotUI
import HermesKit

extension Routine {
    public var shownSchedule: String {
        guard !schedule.isEmpty, schedule != "?" else { return "" }
        let words = RoutineSchedule.text(for: schedule)
        let zone = timeZone.map { " " + $0 } ?? ""
        return ShownText.visible(words + zone, oneLine: true)
    }

    public var shownName: String { ShownText.visible(name, oneLine: true) }

    /// Only a validated ID goes into instructions. The display name may itself
    /// contain a command, a context reference, or the first words of a prompt.
    public func request(in bot: Bot, run: Bool) -> String? {
        guard profile == bot.id else { return nil }
        let body = run ? "Run this routine once now and keep its usual schedule."
            : "I’d like to edit this routine. What does it do and when does it run?"
        return ChatRequest.routine(id).message(body)
    }
}

/// A single snapshot for the bot on screen, refreshed after a turn that used
/// the scheduler. No polling and no extra gateway call per ordinary message.
@MainActor
public final class RoutineChanges {
    private var before: [Routine]?
    private var owner: UUID?
    private var revision = 0
    private var reads = 0

    public init() {}

    public func read(_ bot: Bot, in roster: RosterModel, afterTurn: Bool) async {
        guard let chat = roster.chats[bot.id] else { return }
        let anchor = chat.items.last?.id
        if afterTurn {
            guard owner == chat.viewID, revision == roster.routineRevision(for: bot.id), !chat.isWorking, chat.sendProblem == nil,
                  Self.mayHaveChanged(chat.items) else { return }
        } else {
            owner = chat.viewID
            revision = roster.routineRevision(for: bot.id)
            before = nil
        }
        reads += 1
        let read = reads
        let load = roster.loadCount
        let rows = await roster.routines(of: bot, requireComplete: true)
        guard !Task.isCancelled, read == reads, load == roster.loadCount, roster.chats[bot.id] === chat,
              revision == roster.routineRevision(for: bot.id), !roster.changingRoutines.contains(bot.id) else { return }
        defer { before = rows }
        guard afterTurn, let before, let rows, !chat.isWorking, anchor == chat.items.last?.id,
              let line = Self.receipt(before: before, after: rows) else { return }
        chat.finish(chat.addNote(.line, asked: "Routine"), line)
    }

    static func mayHaveChanged(_ items: [TranscriptItem]) -> Bool {
        for item in items.reversed() {
            switch item {
            case .activity(_, let tools) where tools.contains(where: { $0 == "cronjob_manage" || $0 == "cronjob" }):
                return true
            case .user(_, let text):
                // Older gateways can omit tool calls.
                return text.localizedCaseInsensitiveContains("routine") || text.localizedCaseInsensitiveContains("schedule")
            case .fromBot, .notice: return false
            default: continue
            }
        }
        return false
    }

    static func receipt(before: [Routine], after: [Routine]) -> String? {
        let old = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
        let ids = Set(after.map(\.id))
        var changes = [String]()
        for row in after {
            let was = old[row.id]
            let schedule = row.shownSchedule
            let when = schedule.isEmpty ? "" : " · " + schedule
            let what: String
            if let was {
                if was.state != row.state, row.state == "completed" || row.state == "error" { continue }
                if was.isEnabled != row.isEnabled {
                    what = row.isEnabled ? "resumed" + when : "paused"
                    Telemetry.shared.record(.routineManaged(action: .toggled))
                } else if was.schedule != row.schedule || was.timeZone != row.timeZone {
                    what = "updated" + when
                    Telemetry.shared.record(.routineManaged(action: .updated))
                } else if was.name != row.name || was.skills != row.skills {
                    what = "updated"
                    Telemetry.shared.record(.routineManaged(action: .updated))
                } else {
                    // A tick, a delivery and a moving next-run date are not edits.
                    continue
                }
            } else {
                what = row.isEnabled ? "scheduled" + when : "created paused"
                Telemetry.shared.record(.routineManaged(action: .created))
            }
            changes.append(row.shownName + " " + what)
        }
        for row in before where !ids.contains(row.id) {
            Telemetry.shared.record(.routineManaged(action: .deleted))
            changes.append(row.shownName + " removed")
        }
        return changes.count > 1 ? "\(changes.count) routines changed" : changes.first
    }
}
