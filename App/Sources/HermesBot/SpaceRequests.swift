import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

struct NewSpace: View {
    let roster: RosterModel
    let open: (Bot) -> Void
    @State private var chosen: Bot.ID?

    var body: some View {
        let bots = roster.bots.filter { !roster.deleting.contains($0.id) }
        let current = chosen ?? roster.mainBot?.id
        let bot = bots.first { $0.id == current }
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 6) {
                if let bot { BotAvatar(roster.look(for: bot), size: 26) }
                Menu(bot?.title ?? "Choose a bot") {
                    ForEach(bots) { option in
                        Button { chosen = option.id } label: {
                            if current == option.id { Label(option.title, systemImage: "checkmark") }
                            else { Text(verbatim: option.title) }
                        }
                    }
                }
                .font(.headline).lineLimit(1).menuStyle(.borderlessButton).fixedSize()
            }
            if let bot {
                SpaceComposer(roster: roster, bot: bot, panel: nil, open: open)
            }
        }
        .padding(.horizontal, 22).padding(.bottom, 22)
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The request and its draft belong to this panel. Loading the recipient's
/// history must never consume the chat's own words, attachments or queue.
struct SpaceComposer: View {
    let roster: RosterModel
    let bot: Bot
    let panel: SpacePanel?
    let open: (Bot) -> Void
    @State private var action = Action.ask
    @State private var drafts: [Action: String] = [:]
    @State private var operation: Task<Void, Never>?
    @State private var problem: String?
    @FocusState private var focused: Bool
    @Environment(\.openSpaces) private var openSpaces
    @Environment(\.colorScheme) private var scheme

    private enum Action: Hashable {
        case ask, schedule, redesign
        var starter: String {
            switch self {
            case .ask: ""
            case .schedule: "Update this Space every morning. Only let me know if something needs my attention."
            case .redesign: "Redesign this Space to fit the card. Keep the most useful information up front and put the rest in the expanded view."
            }
        }
    }

    private var request: SpaceRequest {
        guard let panel else { return .build }
        switch action {
        case .ask: return .ask(panel.path)
        case .schedule: return .schedule(panel.path)
        case .redesign: return .redesign(panel.path)
        }
    }

    private var text: Binding<String> {
        Binding(get: { drafts[action] ?? action.starter }, set: { drafts[action] = $0 })
    }

    private var words: String { text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var theme: Theme { Theme(scheme) }
    private var ready: Bool { !words.isEmpty && operation == nil && roster.connectionIssue == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let problem {
                HStack {
                    Text(problem).foregroundStyle(theme.secondaryText)
                    Button("Open chat") { open(bot) }.buttonStyle(.borderless)
                }
            }
            if panel == nil {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        field("What should this bot keep track of?")
                            .lineLimit(3...7).padding(14)
                            .background(theme.composer, in: .rect(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.hairline))
                        if words.isEmpty || BotStarter.allCases.contains(where: { $0.space.text == words }) {
                            VStack(spacing: 0) {
                                ForEach(BotStarter.allCases) { starter in
                                    WhenHovered { hovered in
                                        Button { text.wrappedValue = starter.space.text; focused = true } label: {
                                            HStack(spacing: 10) {
                                                Image(systemName: starter.symbol).frame(width: 18).foregroundStyle(theme.secondaryText)
                                                Text(starter.space.title)
                                                Spacer()
                                                if words == starter.space.text { Image(systemName: "checkmark") }
                                            }
                                            .padding(.horizontal, 10).frame(height: 33)
                                            .background(hovered ? theme.hover : .clear, in: .rect(cornerRadius: 9))
                                            .contentShape(Rectangle())
                                        }.buttonStyle(.plain).disabled(operation != nil)
                                    }
                                }
                            }.padding(.top, 4)
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button(operation == nil ? "Create Space" : "Opening chat…", action: send)
                        .buttonStyle(PillButtonStyle(isPrimary: true)).disabled(!ready)
                }
            } else {
                if action != .ask {
                    HStack {
                        Text(request.label).font(.headline)
                        Button("Cancel") { action = .ask }.buttonStyle(.borderless)
                    }
                }
                HStack(spacing: 10) {
                    Menu {
                        Button("Schedule updates", systemImage: "clock") { action = .schedule }
                        Button("Redesign this Space", systemImage: "paintbrush") { action = .redesign }
                    } label: {
                        Image(systemName: "plus").font(.system(size: 15)).frame(width: 26, height: 28)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Space actions").help("Space actions")
                    field("Ask \(bot.title)…").lineLimit(1...5)
                    Button(action: send) {
                        Image(systemName: "arrow.up").font(.system(size: 14, weight: .semibold))
                            .frame(width: 30, height: 30).foregroundStyle(theme.canvas)
                            .background(ready ? theme.text : theme.secondaryText, in: Circle())
                    }.buttonStyle(.plain).disabled(!ready).accessibilityLabel("Send to \(bot.title)")
                }
                .padding(8)
                .background(theme.composer, in: .rect(cornerRadius: 23))
                .overlay(RoundedRectangle(cornerRadius: 23).strokeBorder(theme.hairline))
                .shadow(color: theme.floatShadow, radius: 6, y: 2)
            }
        }
        .onAppear { if panel == nil { focused = true } }
        .onDisappear { operation?.cancel() }
        .onChange(of: bot.id) { operation?.cancel(); problem = nil }
        .onChange(of: action) { operation?.cancel(); problem = nil; focused = true }
        .onChange(of: words) { operation?.cancel(); problem = nil }
    }

    private func field(_ prompt: String) -> some View {
        TextField(prompt, text: text, axis: .vertical)
            .font(.system(size: 14)).textFieldStyle(.plain).focused($focused)
            .onSubmit(send)
    }

    private func send() {
        guard ready, let opening = openSpaces.panel?.wrappedValue, opening.isSpaces else { return }
        let load = roster.loadCount
        let chat = roster.chat(for: bot)
        let request = request
        let message = request.message(words)
        problem = nil
        operation = Task { @MainActor in
            defer { operation = nil }
            if chat.phase != .loaded { await chat.load(bot, from: roster) }
            guard !Task.isCancelled, openSpaces.panel?.wrappedValue == opening else { return }
            guard load == roster.loadCount, let current = roster.bots.first(where: { $0.id == bot.id }),
                  current.chat?.id == bot.chat?.id, !roster.deleting.contains(bot.id), roster.chat(for: current) === chat,
                  panel.map({ current.spacePanels.contains($0) }) ?? true else {
                problem = "This chat is unavailable."
                return
            }
            guard chat.unsentSpace == nil else {
                problem = "Check the unsent request in \(bot.title)’s chat first."
                return
            }
            guard chat.sendSpace(message, creating: request == .build, to: current, through: roster) else {
                problem = chat.isWorking || !chat.questions.open.isEmpty
                    ? "Wait for \(bot.title) to finish or open the chat." : "Couldn’t start this request. Try again."
                return
            }
            open(current)
        }
    }
}

struct KeepInSpaces: View {
    let roster: RosterModel
    let bot: Bot
    let chat: ChatModel
    let path: String
    let updated: () -> Void
    @Environment(\.openSpaces) private var openSpaces
    @State private var saving = false
    @State private var failed = false

    var body: some View {
        if let current = roster.bots.first(where: { $0.id == bot.id }), !roster.deleting.contains(bot.id),
           SpacePanel(botID: bot.id, path: path, title: SpacePanel.suggestedTitle(path: path)) != nil {
            HStack(spacing: 12) {
                if let saved = current.spacePanels.first(where: { $0.path == path }) {
                    let recent = chat.addedSpace == saved
                    Label(recent ? "Added to Spaces" : "In Spaces", systemImage: "checkmark").foregroundStyle(.secondary)
                    Button("Open") { openSpaces(saved) }
                    if recent { Button("Undo") { save(current, undo: saved) } }
                } else if !roster.cannotEditBots {
                    Button("Add to Spaces", systemImage: "square.stack") { save(current) }
                }
                if failed { Text("Couldn’t update Spaces. Try again.").foregroundStyle(.secondary) }
            }
            .buttonStyle(.borderless).font(.system(size: 12, weight: .medium))
            .disabled(saving)
        }
    }

    private func save(_ bot: Bot, undo: SpacePanel? = nil) {
        let load = roster.loadCount
        saving = true
        Task {
            if let undo {
                failed = !(await roster.keepPanel(undo, adding: false, in: load))
                if !failed && chat.addedSpace == undo { chat.clearAddedSpace() }
            } else {
                failed = await roster.keepNewSpace(at: path, for: bot, in: load) == nil
                if !failed { chat.keptPreview(at: path) }
            }
            saving = false
            if !failed { updated() }
        }
    }
}

struct SpaceRecovery: View {
    let roster: RosterModel
    let bot: Bot
    let chat: ChatModel
    let item: ChatModel.UnsentSpace
    @State private var failed = false
    @State private var retrying = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: ChatRequest.split(item.message)?.body ?? item.message).lineLimit(4)
            Text(item.reason ?? (item.unconfirmed ? "Check the chat before sending again." : "Request not sent."))
                .foregroundStyle(.secondary)
            HStack {
                Button(item.unconfirmed ? "Send again" : "Try Again") {
                    retrying = true
                    Task {
                        failed = !(await chat.retrySpace(item, to: bot, through: roster))
                        retrying = false
                    }
                }.disabled(chat.isWorking || retrying || roster.connectionIssue != nil)
                Button("Dismiss") { chat.clearUnsentSpace() }
                if failed { Text("Couldn’t start this request. Try again.").foregroundStyle(.secondary) }
            }
        }
        .padding(14).background(.quinary, in: .rect(cornerRadius: 14))
    }
}
