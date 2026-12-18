import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

private extension Goal {
    var stateLabel: String {
        switch status {
        case .active: "Active"
        case .waiting: "Waiting"
        case .paused: "Paused"
        case .done: "Complete"
        case .unknown: "Status unavailable"
        }
    }

    var subject: String { ShownText.visible(title, oneLine: true) }
}

/// One entry in details. In chat only the current goal appears, alongside the work.
struct GoalRow: View {
    let bot: Bot
    let roster: RosterModel
    let chat: ChatModel
    var details = false
    @Environment(DetailsAsk.self) private var asks
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isWide) private var isWide
    @State private var showing = false
    @State private var returnToChat = false

    private struct Read: Equatable {
        let active: Bool
        let session: String?
        let connection: ObjectIdentifier?
    }

    var body: some View {
        let theme = Theme(scheme)
        let goals = chat.goals
        let current = goals.current(bot, in: roster)
        let read = Read(active: phase == .active, session: bot.chat?.liveID,
                        connection: roster.connectionID)
        VStack(spacing: 0) {
            if details {
                Button { showing = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "target").foregroundStyle(theme.secondaryText)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: current?.goal?.subject ?? "Set a goal")
                                .font(.system(size: 17)).foregroundStyle(theme.text).lineLimit(2)
                            if let goal = current?.goal {
                                Text(goal.stateLabel).font(.system(size: 14)).foregroundStyle(theme.secondaryText)
                            }
                        }
                        Spacer(minLength: 0)
                        chevron.foregroundStyle(theme.secondaryText)
                    }
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .frame(minHeight: 52).contentShape(Rectangle())
                }
                .buttonStyle(DetailsRowStyle())
            } else if let goal = current?.goal, goal.status != .done {
                Button { showing = true } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(systemName: "target")
                        let label = Text(goal.status == .active ? "Goal" : goal.stateLabel).fontWeight(.medium)
                        Text("\(label) · \(Text(verbatim: goal.subject))")
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        chevron
                    }
                    .font(.subheadline)
                    .foregroundStyle(theme.secondaryText)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Goal, \(goal.stateLabel), \(goal.subject)")
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
        .disabled(goals.changing || roster.deleting.contains(bot.id))
        .task(id: read) {
            if !details, read.active { await goals.follow(bot, in: roster) }
        }
        .onChange(of: bot.chat?.lastActive) {
            // Older gateways may only report the changed chat. Keep the event stream intact.
            if !details, read.active { Task { await goals.read(bot, in: roster) } }
        }
        .onChange(of: showing) { asks.goalOpen = showing }
        .onDisappear { if showing { asks.goalOpen = false } }
        .sheet(isPresented: $showing, onDismiss: {
            if returnToChat && details && !isWide { dismiss() }
            returnToChat = false
        }) {
            GoalSheet(bot: bot, roster: roster, chat: chat) { sent in
                returnToChat = sent
                showing = false
            }
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold))
    }
}

private struct GoalSheet: View {
    let bot: Bot
    let roster: RosterModel
    let chat: ChatModel
    let close: (Bool) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var words = ""
    @State private var clearing: GoalSnapshot?
    @FocusState private var writing: Bool

    var body: some View {
        let theme = Theme(scheme)
        let goals = chat.goals
        let snapshot = goals.current(bot, in: roster)
        let title = ChatGoals.objective(words)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let snapshot, let goal = snapshot.goal {
                        Text(verbatim: goal.subject).font(.title3.weight(.semibold)).textSelection(.enabled)
                        Group {
                            if let turns = goal.turns, let limit = goal.limit {
                                Text("\(goal.stateLabel) · \(turns) of \(limit) turns used")
                            } else {
                                Text(goal.stateLabel)
                            }
                        }
                        .font(.subheadline).foregroundStyle(theme.secondaryText)
                        if let reason = goal.reason, !reason.isEmpty {
                            Text(verbatim: ShownText.visible(reason, oneLine: false)).textSelection(.enabled)
                        }
                        if goals.canControl && goal.status != .unknown { actions(goal, snapshot) }
                    } else if snapshot != nil && goals.canCreate(in: roster) {
                        TextField("What should \(bot.title) accomplish?", text: $words, axis: .vertical)
                            .focused($writing)
                            .lineLimit(3...10)
                            .padding(16)
                            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 18))
                            .onAppear { writing = true }
                        Text("\(bot.title) keeps working in this chat until the goal is met, you pause it, or it reaches its turn limit.")
                            .font(.subheadline).foregroundStyle(theme.secondaryText)
                    } else {
                        Text("Couldn’t check the goal.")
                        Button("Check again") { Task { await goals.read(bot, in: roster) } }
                    }
                    if snapshot?.goal == nil || snapshot?.goal?.status == .paused {
                        if !chat.questions.open.isEmpty {
                            Text("Answer the question in chat first.").font(.subheadline).foregroundStyle(theme.secondaryText)
                        } else if chat.isWorking {
                            Text("Wait for \(bot.title) to finish replying.").font(.subheadline).foregroundStyle(theme.secondaryText)
                        }
                    }
                    if let problem = goals.problem { Text(problem).font(.subheadline).foregroundStyle(theme.secondaryText) }
                    if goals.changing { ProgressView() }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
                .disabled(goals.changing)
            }
            .background(theme.canvas)
            .navigationTitle(snapshot?.goal == nil ? "Set a goal" : "Goal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if snapshot?.goal != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { close(false) }.disabled(goals.changing)
                    }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { close(false) }.disabled(goals.changing)
                    }
                }
                if let snapshot, snapshot.goal == nil, goals.canCreate(in: roster) {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Start") { change(.start(title), snapshot) }
                            .disabled(title.isEmpty || goals.changing || chat.isWorking || !chat.questions.open.isEmpty)
                    }
                }
            }
        }
        .interactiveDismissDisabled(goals.changing)
        .presentationDetents(snapshot?.goal == nil ? [.medium, .large] : [.height(326), .large])
        .alert("Clear this goal?", isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } }),
               presenting: clearing) { original in
            Button("Clear goal", role: .destructive) { change(.control(.clear), original) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("The chat will stay here.") }
        .task { await goals.read(bot, in: roster) }
    }

    private func actions(_ goal: Goal, _ snapshot: GoalSnapshot) -> some View {
        HStack(spacing: 14) {
            if goal.status == .active || goal.status == .waiting {
                Button("Pause", systemImage: "pause.fill") { change(.control(.pause), snapshot) }
            } else if goal.status == .paused {
                Button("Resume", systemImage: "play.fill") { change(.control(.resume), snapshot) }
                    .disabled(chat.isWorking || !chat.questions.open.isEmpty)
            }
            Button(role: .destructive) { clearing = snapshot } label: {
                Text("Clear goal").foregroundStyle(.red)
            }
        }
        .buttonStyle(.glass)
        .controlSize(.large)
    }

    private func change(_ change: ChatGoals.Change, _ snapshot: GoalSnapshot) {
        Task {
            if await chat.goals.change(change, from: snapshot, for: bot, in: roster) {
                switch change {
                case .start, .control(.resume): close(true)
                case .control(.clear): close(false)
                case .control(.pause): break
                }
            }
        }
    }
}
