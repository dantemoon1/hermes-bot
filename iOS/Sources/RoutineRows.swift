import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

struct RoutineRows: View {
    let bot: Bot
    let roster: RosterModel
    let theme: Theme
    let load: Int
    @Binding var problem: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isWide) private var isWide
    @Environment(\.scenePhase) private var phase
    @Environment(DetailsAsk.self) private var asks
    @State private var rows: [Routine] = []
    @State private var pending: Routine.ID?

    private struct Read: Equatable {
        let active: Bool
        let changing: Bool
        let revision: Int
    }

    var body: some View {
        let read = Read(active: phase == .active, changing: roster.changingRoutines.contains(bot.id),
                        revision: roster.routineRevision(for: bot.id))
        VStack(spacing: 0) {
            ForEach(rows) { routine in
                if routine.profile == bot.id {
                    Menu {
                        if routine.canChange {
                            Button(routine.isEnabled ? "Pause" : "Resume",
                                   systemImage: routine.isEnabled ? "pause.circle" : "play.circle") { toggle(routine) }
                        }
                        if routine.canChange, let text = routine.request(in: bot, run: true) {
                            Button("Run in chat", systemImage: "play") { suggest(text) }
                        }
                        if let text = routine.request(in: bot, run: false) {
                            Button("Edit in chat", systemImage: "pencil") { suggest(text) }
                        }
                    } label: { row(routine, menu: true) }
                    .buttonStyle(DetailsRowStyle())
                    .disabled(read.changing || pending != nil)
                } else {
                    row(routine, menu: false)
                }
                theme.hairline.frame(height: 1).padding(.leading, 16)
            }
            Button {
                suggest(ChatRequest.newRoutine.message("Help me set up a routine for this chat."))
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "clock.badge.plus")
                        .foregroundStyle(theme.secondaryText)
                    Text("Create a routine").foregroundStyle(theme.text)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.secondaryText)
                }
                .font(.system(size: 17))
                .padding(.horizontal, 16)
                .frame(height: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(DetailsRowStyle())
        }
        .disabled(roster.deleting.contains(bot.id))
        .task(id: read) {
            guard read.active, !read.changing, load == roster.loadCount else { return }
            let latest = await roster.routines(of: bot)
            guard !Task.isCancelled, load == roster.loadCount else { return }
            if let latest {
                rows = latest
                if problem == "Couldn’t refresh routines." { problem = nil }
            } else if !rows.isEmpty, problem == nil {
                problem = "Couldn’t refresh routines."
            }
        }
    }

    private func suggest(_ text: String) {
        guard load == roster.loadCount, !roster.deleting.contains(bot.id),
              roster.bots.contains(where: { $0.id == bot.id }) else { return }
        let chat = roster.chat(for: bot)
        guard chat.draft.isEmpty, chat.attachments.isEmpty, chat.filesBeingRead == 0,
              chat.questions.clarifying == nil, VoiceRecorder.draft(for: chat).phase == .idle else {
            problem = "Finish your draft in chat first."
            return
        }
        problem = nil
        // Let the person review or send right away. Raising the keyboard
        // while popping Details can leave the composer behind it.
        chat.draft = text
        if isWide { asks.showPane(false) } else { dismiss() }
    }

    private func toggle(_ routine: Routine) {
        guard pending == nil, load == roster.loadCount else { return }
        problem = nil
        pending = routine.id
        Task {
            let saved = await roster.toggleRoutine(routine, of: bot, in: load)
            guard load == roster.loadCount else { return }
            pending = nil
            if !saved { problem = "Couldn’t confirm the change to \(routine.shownName)." }
        }
    }

    private func row(_ routine: Routine, menu: Bool) -> some View {
        let when = RoutineWording.when(routine)
        let result = RoutineWording.last(routine)
        let source = routine.skills.first.map { ShownText.visible($0, oneLine: true) }
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: routine.shownName)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(theme.text)
                    .lineLimit(2)
                    .opacity(routine.isEnabled ? 1 : 0.55)
                Spacer(minLength: 8)
                if pending == routine.id {
                    ProgressView().controlSize(.small)
                } else if menu {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16, weight: .semibold))
                        .accessibilityHidden(true)
                }
            }
            if !when.isEmpty { Text(verbatim: when).font(.system(size: 14)) }
            if !result.isEmpty || source != nil {
                let last = Text(verbatim: result).foregroundStyle(RoutineWording.failed(routine) ? Color.red : theme.secondaryText)
                let skill = source.map { (result.isEmpty ? "Uses " : " · ") + $0 } ?? ""
                Text("\(last)\(skill)").font(.system(size: 13)).lineLimit(2)
            }
        }
        .foregroundStyle(theme.secondaryText)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
    }
}

enum RoutineWording {
    static func when(_ routine: Routine) -> String {
        var parts = [String]()
        if routine.state == "completed" { parts.append("Finished") }
        else if routine.state == "error" { parts.append("Schedule error") }
        else if !routine.isEnabled { parts.append("Paused") }
        if !routine.shownSchedule.isEmpty { parts.append(routine.shownSchedule) }
        if let next = routine.nextRun { parts.append("Next " + time(next)) }
        return parts.joined(separator: " · ")
    }

    static func failed(_ routine: Routine) -> Bool {
        switch routine.outcome {
        case .failed, .deliveryFailed, .deliveryUnconfirmed, .missed: true
        default: false
        }
    }

    static func last(_ routine: Routine) -> String {
        let words: String
        switch routine.outcome {
        case .failed: words = "Couldn’t run"
        case .deliveryFailed: words = "Couldn’t deliver"
        case .deliveryUnconfirmed: words = "Delivery unconfirmed"
        case .cancelled: words = "Cancelled"
        case .completed: words = "Ran"
        case .missed: return "Couldn’t start"
        case nil: words = routine.lastRun == nil ? "" : "Last run"
        }
        return words + (routine.lastRun.map { " " + time($0) } ?? "")
    }

    private static func time(_ date: Date) -> String {
        let clock = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return "today, " + clock }
        if Calendar.current.isDateInTomorrow(date) { return "tomorrow, " + clock }
        if Calendar.current.isDateInYesterday(date) { return "yesterday, " + clock }
        return ChatDate.text(for: date)
    }
}
