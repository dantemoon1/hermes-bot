import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

extension EnvironmentValues {
    @Entry var openSpaces = OpenSpaces()
    @Entry var spacesPresented = false
}

struct OpenSpaces {
    var panel: Binding<Panel?>?

    func callAsFunction(_ initial: SpacePanel?) {
        if panel?.wrappedValue == nil { panel?.wrappedValue = .spaces(initial) }
    }
}

/// Spaces covers either sidebar without selecting a different conversation.
struct SpacesPanel: View {
    let roster: RosterModel
    let previews: SpacePreviews
    let close: () -> Void
    @State private var selected: SpacePanel?
    @State private var creating = false
    @State private var removing: SpacePanel?
    @State private var moving = false
    @State private var problem: String?
    @State private var refresh: [String: Int] = [:]
    @State private var drag: (token: String, panel: SpacePanel)?
    @State private var destination: SpacePanel?
    @Environment(\.colorScheme) private var scheme

    init(roster: RosterModel, previews: SpacePreviews, initial: SpacePanel?, close: @escaping () -> Void) {
        self.roster = roster
        self.previews = previews
        self.close = close
        _selected = State(initialValue: initial)
    }

    private var theme: Theme { Theme(scheme) }

    private func back() {
        problem = nil
        if creating { creating = false }
        else if selected != nil { selected = nil }
        else { close() }
    }

    private func open(_ bot: Bot) {
        guard roster.bots.contains(where: { $0.id == bot.id }), !roster.deleting.contains(bot.id) else {
            problem = "This chat is unavailable."
            return
        }
        roster.appMode = .bots
        roster.selectedID = bot.id
        close()
    }

    var body: some View {
        GeometryReader { window in
            content(width: window.size.width)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func content(width: CGFloat) -> some View {
        let panels = roster.spacePanels
        let total = panels.count + roster.creatingSpaces.count
        let empty = total == 0
        let count = min(max(1, total), Self.columns(for: width - 2 * (24 + 22)))
        let gridWidth = CGFloat(count * 420 + (count - 1) * 16 + 44)
        let gridHeight: CGFloat = total <= count ? 404 : 880
        let shape = RoundedRectangle(cornerRadius: 22)
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                if selected != nil || creating {
                    RoundButton(symbol: "chevron.left", label: "Back to Spaces", action: back)
                }
                Text(creating ? "New Space" : selected?.title ?? "Spaces")
                    .font(.system(size: 17, weight: .semibold)).lineLimit(1)
                Spacer()
                ConnectionStatus(roster: roster, compact: selected != nil && width < 710)
                    .layoutPriority(1)
                if let selected, panels.contains(selected), let bot = owner(selected) {
                    ownerButton(bot)
                    menu(selected, bot: bot, panels: panels)
                } else if !creating && !empty {
                    Button { creating = true } label: { Label("New Space", systemImage: "plus") }
                        .buttonStyle(PillButtonStyle(isPrimary: false))
                }
                RoundButton(symbol: "xmark", label: "Close Spaces", action: close)
            }
            .padding(.horizontal, 22).frame(height: 68)
            if let problem {
                Text(problem).foregroundStyle(theme.secondaryText).padding(.bottom, 8)
            }
            ZStack {
                if empty {
                    VStack(spacing: 12) {
                        Image(systemName: "square.stack").font(.system(size: 32)).foregroundStyle(theme.secondaryText)
                        Text("What would you like to track?").font(.title2.weight(.semibold))
                        Text("Ask a bot to make a Space for your reading list, your week or anything else you check often.")
                            .foregroundStyle(theme.secondaryText).multilineTextAlignment(.center).frame(maxWidth: 320)
                        Button("New Space") { creating = true }.buttonStyle(PillButtonStyle(isPrimary: true)).padding(.top, 6)
                    }
                    .opacity(creating ? 0 : 1).allowsHitTesting(!creating).accessibilityHidden(creating)
                } else {
                    grid(panels, count: count)
                        .opacity(selected == nil && !creating ? 1 : 0)
                        .allowsHitTesting(selected == nil && !creating)
                        .accessibilityHidden(selected != nil || creating)
                }
                if creating {
                    NewSpace(roster: roster, open: open)
                } else if let selected, panels.contains(selected), let bot = owner(selected) {
                    VStack(spacing: 14) {
                        ScrollView {
                            page(selected, card: false).padding(.horizontal, 22)
                        }
                        SpaceComposer(roster: roster, bot: bot, panel: selected, open: open)
                            .padding(.horizontal, 22).padding(.bottom, 20)
                    }
                    .frame(maxWidth: 800).id(selected)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: selected != nil ? 800 : creating || empty ? 490 : gridWidth,
               maxHeight: selected != nil ? 880 : creating ? 470 : empty ? 340 : gridHeight)
        .background(theme.canvas, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(theme.hairline))
        .shadow(color: .black.opacity(0.22), radius: 30, y: 10)
        .padding(.horizontal, 24).padding(.top, 40).padding(.bottom, 24)
        .foregroundStyle(theme.text)
        .background {
            Button("Back", action: back).keyboardShortcut(.cancelAction)
                .opacity(0).accessibilityHidden(true)
        }
        .onChange(of: panels, initial: true) {
            if let selected, !panels.contains(selected) { self.selected = nil }
        }
        .confirmationDialog("Remove “\(removing?.title ?? "this Space")” from Spaces?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { panel in
            Button("Remove from Spaces", role: .destructive) {
                let load = roster.loadCount
                problem = nil
                Task {
                    if !(await roster.keepPanel(panel, adding: false, in: load)) {
                        problem = "Couldn’t remove this Space. Try again."
                    }
                }
            }
        } message: { _ in Text("Its file and scheduled updates stay with the bot.") }
    }

    private func owner(_ panel: SpacePanel) -> Bot? {
        roster.bots.first { $0.id == panel.botID }
    }

    private func ownerButton(_ bot: Bot) -> some View {
        Button { open(bot) } label: {
            HStack(spacing: 6) {
                BotAvatar(roster.look(for: bot), size: 18)
                Text(verbatim: bot.title).lineLimit(1)
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(theme.secondaryText)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).help("Open chat with \(bot.title)").accessibilityLabel("Open chat with \(bot.title)")
    }

    private func page(_ panel: SpacePanel, card: Bool) -> some View {
        SpacePage(roster: roster, panel: panel, previews: previews, card: card,
                  active: !card || (selected == nil && !creating), refresh: refresh[panel.id] ?? 0)
    }

    static func columns(for width: CGFloat) -> Int {
        min(3, max(1, Int((width + 16) / (330 + 16))))
    }

    private func grid(_ panels: [SpacePanel], count: Int) -> some View {
        let column = GridItem(.flexible(maximum: 420), spacing: 16, alignment: .top)
        return ScrollView {
            LazyVGrid(columns: Array(repeating: column, count: count), spacing: 16) {
                ForEach(roster.creatingSpaces, id: \.item.id) { entry in
                    VStack(spacing: 6) {
                        Button { open(entry.bot) } label: {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(verbatim: entry.item.subject).font(.headline).lineLimit(3)
                                HStack {
                                    if entry.item.status == .creating { ProgressView().controlSize(.small) }
                                    Text(entry.item.spaceStatus).foregroundStyle(theme.secondaryText)
                                }
                            }
                            .padding(20).frame(maxWidth: .infinity, minHeight: 160, alignment: .leading)
                            .background(theme.raised, in: .rect(cornerRadius: 18))
                            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(theme.bubbleEdge))
                        }.buttonStyle(.plain).help("Open chat")
                        HStack {
                            ownerButton(entry.bot)
                            Spacer()
                            if entry.item.status != .creating && entry.item.status != .waiting {
                                Button("Dismiss") { entry.chat.dismissCreation(entry.item.id) }.buttonStyle(.borderless)
                            }
                        }.padding(.horizontal, 6)
                    }
                }
                ForEach(panels, id: \.self) { panel in
                    if let bot = owner(panel) {
                        tile(panel, bot: bot, panels: panels)
                    }
                }
            }
            .padding(.horizontal, 22).padding(.bottom, 22)
            .frame(maxWidth: .infinity)
        }
    }

    private func tile(_ panel: SpacePanel, bot: Bot, panels: [SpacePanel]) -> some View {
        VStack(spacing: 4) {
            Button { selected = panel } label: {
                page(panel, card: true)
                    .allowsHitTesting(false).accessibilityHidden(true).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel("Open \(panel.title), \(bot.title)")
            .help("Open \(panel.title)")
            .overlay {
                if destination == panel { RoundedRectangle(cornerRadius: 18).strokeBorder(theme.unread, lineWidth: 2) }
            }
            .contextMenu { options(panel, bot: bot, panels: panels) }
            .onDrag {
                guard roster.canMoveSpaces, !moving, panels.count > 1 else { return NSItemProvider() }
                let token = UUID().uuidString
                drag = (token, panel)
                return NSItemProvider(object: token as NSString)
            }
            .dropDestination(for: String.self) { tokens, _ in
                guard let drag, tokens == [drag.token], let index = panels.firstIndex(of: panel) else { return false }
                self.drag = nil
                move(drag.panel, to: index, in: panels)
                return true
            } isTargeted: { target in
                destination = target && drag != nil ? panel : nil
            }
            HStack {
                ownerButton(bot)
                Spacer()
                menu(panel, bot: bot, panels: panels)
            }
            .padding(.horizontal, 6)
        }
    }

    private func menu(_ panel: SpacePanel, bot: Bot, panels: [SpacePanel]) -> some View {
        Menu { options(panel, bot: bot, panels: panels) } label: {
            Image(systemName: "ellipsis").font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.secondaryText).frame(width: 26, height: 24).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Space options").accessibilityLabel("Options for \(panel.title)")
    }

    @ViewBuilder private func options(_ panel: SpacePanel, bot: Bot, panels: [SpacePanel]) -> some View {
        Button("Refresh", systemImage: "arrow.clockwise") { refresh[panel.id, default: 0] += 1 }
        Button("Open chat", systemImage: "bubble.left") { open(bot) }
        if selected == nil, roster.canMoveSpaces, panels.count > 1, let index = panels.firstIndex(of: panel) {
            Divider()
            if index > 1 { Button("Move to front") { move(panel, to: 0, in: panels) }.disabled(moving) }
            if index > 0 { Button("Move earlier") { move(panel, to: index - 1, in: panels) }.disabled(moving) }
            if index < panels.count - 1 { Button("Move later") { move(panel, to: index + 1, in: panels) }.disabled(moving) }
        }
        Divider()
        Button("Remove from Spaces…", role: .destructive) { removing = panel }
    }

    private func move(_ panel: SpacePanel, to index: Int, in panels: [SpacePanel]) {
        guard !moving, roster.canMoveSpaces, panels == roster.spacePanels, panels.indices.contains(index),
              panels[index] != panel else { return }
        moving = true
        problem = nil
        let load = roster.loadCount
        Task {
            if !(await roster.moveSpace(panel, to: index, in: load)) {
                problem = "Couldn’t save the new order. Try moving the Space again."
            }
            moving = false
        }
    }
}

private extension ChatModel.SpaceCreation {
    var spaceStatus: String {
        switch status {
        case .creating: "Creating…"
        case .waiting: "Waiting for your reply"
        case .review: "Review in chat"
        case .uncertain: "Couldn’t confirm delivery. Check chat."
        case .failed: "Couldn’t create Space"
        }
    }
}
