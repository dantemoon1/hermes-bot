import HermesBotUI
import SwiftUI

/// A self-contained introduction. Returning to setup or Settings discards the entire trip.
struct TryHermie: View {
    let fromSetup: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var quiet
    @State private var crew = SampleCrew()
    @State private var page = ModeTurn.Page.bots
    @State private var path: [SampleCrew.Chat] = []
    @State private var space: SampleSpace?
    @State private var replay = false

    var body: some View {
        NavigationStack(path: $path) {
            TabView(selection: $page) {
                list {
                    ForEach(SampleSpace.allCases) { item in
                        Button { space = item } label: {
                            SampleSpaceCard(space: item, crew: crew)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Open Space")
                        Label {
                            Text(item.owner.rawValue)
                        } icon: {
                            BotAvatar(item.owner.face, size: 17)
                        }
                        .font(.subheadline).foregroundStyle(.secondary).padding(.leading, 5).padding(.bottom, 14)
                    }
                }.tag(ModeTurn.Page.spaces)
                list {
                    Button {
                        if crew.stay == .deciding { path.append(.trips) }
                        else { space = .lisbon }
                    } label: {
                        VStack(spacing: 0) {
                            LisbonPostcard()
                            HStack {
                                Text(crew.stay == .deciding ? "Review late check-in" : crew.stay.summary)
                                    .font(.headline)
                                Spacer()
                                Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 18).padding(.vertical, 15)
                            .background(Theme(scheme).bubble)
                        }
                        .clipShape(.rect(cornerRadius: 25))
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 16)
                    row(.trips)
                    row(.inbox)
                    row(.hermie)
                }.tag(ModeTurn.Page.bots)
                list {
                    Text("Chats").font(.largeTitle.bold()).padding(.bottom, 10)
                    row(.packing)
                }.tag(ModeTurn.Page.chats)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .background(Theme(scheme).canvas.ignoresSafeArea())
            .safeAreaBar(edge: .bottom) {
                ModeButtons(progress: CGFloat(page.rawValue), selected: page, hasChats: true,
                            botsDot: crew.stay == .deciding, chatsDot: false) { page = $0 }
                    .animation(quiet ? nil : .snappy, value: page)
                    .padding(.bottom, 6)
            }
            .navigationTitle("Sample")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Restart sample", systemImage: "arrow.counterclockwise") { replay = true }
                }
                ToolbarItem(placement: .topBarTrailing) { exit }
            }
            .confirmationDialog("Restart the sample?", isPresented: $replay, titleVisibility: .visible) {
                Button("Restart sample", role: .destructive) { crew = SampleCrew(); page = .bots }
            }
            .navigationDestination(for: SampleCrew.Chat.self) { chat in
                SampleConversation(crew: crew, chat: chat, show: { space = $0 }, open: open)
                    .toolbar { ToolbarItem(placement: .topBarTrailing) { exit } }
            }
        }
        .tint(Theme(scheme).text)
        .sheet(item: $space) { item in
            SampleSpaceDetail(space: item, crew: crew) {
                space = nil
                open(item.owner)
            }
        }
        // The reply belongs to this sample, even when the person leaves Trips to look at their Space.
        .task(id: crew.stay) { [session = crew] in
            guard session.stay == .asking else { return }
            if !quiet {
                do { try await Task.sleep(for: .milliseconds(950)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            session.confirm()
        }
    }

    private func open(_ chat: SampleCrew.Chat) {
        if let index = path.firstIndex(of: chat) {
            path = Array(path.prefix(through: index))
        } else {
            path.append(chat)
        }
    }

    private var exit: some View {
        Button(fromSetup ? "Connect" : "Done") { dismiss() }
            .accessibilityHint(fromSetup ? "Leave the sample and connect to Hermes." : "Return to Settings.")
    }

    private func list(@ViewBuilder _ content: () -> some View) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) { content() }
                .frame(maxWidth: 520).padding(16).frame(maxWidth: .infinity)
        }
    }

    private func row(_ chat: SampleCrew.Chat) -> some View {
        let unread = !crew.read.contains(chat) && (chat == .trips || (chat == .inbox && crew.stay == .confirmed))
        return Button { path.append(chat) } label: {
            HStack(spacing: 14) {
                if chat != .packing { BotAvatar(chat.face, size: 48) }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(chat.rawValue).font(.body.weight(.medium))
                        Spacer()
                        if unread { Circle().fill(Theme(scheme).unread).frame(width: 9, height: 9) }
                    }
                    Text(crew.preview(chat)).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, 10).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(unread ? "Unread" : "")
    }
}

private struct SampleConversation: View {
    let crew: SampleCrew
    let chat: SampleCrew.Chat
    let show: (SampleSpace) -> Void
    let open: (SampleCrew.Chat) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var quiet
    @FocusState private var typing: Bool

    private var working: Bool { crew.stay == .asking && (chat == .trips || chat == .inbox) }
    private var lines: [SampleCrew.Line] { crew.messages[chat] ?? [] }

    var body: some View {
        let theme = Theme(scheme)
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Offline sample · Nothing is sent")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        content(line, theme: theme)
                    }
                    if chat == .inbox && crew.stay == .deciding {
                        Button("Review with Trips") { open(.trips) }.buttonStyle(.bordered)
                    } else if chat == .hermie {
                        Button("Open forecast") { show(.weather) }.buttonStyle(.bordered)
                    }
                    if working { WorkingMark(WorkProgress(began: .now)) }
                    Color.clear.frame(height: 1).id("end")
                }
                .frame(maxWidth: 570).padding(16).frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onChange(of: lines.count) {
                withAnimation(quiet ? nil : .easeOut(duration: 0.25)) { scroll.scrollTo("end", anchor: .bottom) }
            }
        }
        .background(theme.canvas.ignoresSafeArea())
        .safeAreaBar(edge: .bottom, spacing: 0) { composer }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 7) {
                    if chat != .packing { BotAvatar(chat.face, size: 32, isWorking: working) }
                    Text(chat.rawValue).font(.headline).lineLimit(1)
                }
            }
        }
        .onAppear { crew.read.insert(chat) }
    }

    @ViewBuilder
    private func content(_ line: SampleCrew.Line, theme: Theme) -> some View {
        switch line {
        case .me(let words): bubble(words, mine: true, theme: theme)
        case .reply(let words): bubble(words, mine: false, theme: theme)
        case .handoff:
            TeamActivity([.init(name: "Inbox", detail: "Inbox answered", answered: true, queued: false,
                                id: "inbox", face: SampleCrew.Chat.inbox.face)]) { _ in open(.inbox) }
        case .choice:
            if crew.stay == .deciding {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Ask Hotel Alma for a key?", systemImage: "envelope").font(.headline)
                    Text(SampleCrew.note).font(.subheadline)
                    ViewThatFits(in: .horizontal) {
                        HStack { choices.fixedSize(horizontal: true, vertical: false) }
                        VStack(alignment: .leading) { choices }
                    }
                    .controlSize(.large)
                    Text("Sample only. No email will be sent.").font(.footnote).foregroundStyle(.secondary)
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.bubble, in: .rect(cornerRadius: 22))
            }
        case .trip:
            Button { show(.lisbon) } label: {
                HStack(spacing: 12) {
                    Image(systemName: "square.stack").font(.title2)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Lisbon").font(.headline)
                        Text(crew.stay.summary).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
                .padding(16)
                .background(theme.bubble, in: .rect(cornerRadius: 20))
            }.buttonStyle(.plain).accessibilityHint("Open Space")
        }
    }

    @ViewBuilder
    private var choices: some View {
        Button("Not now") { crew.decide(send: false) }.buttonStyle(.bordered)
        Button { crew.decide(send: true) } label: {
            Text("Send note").foregroundStyle(Theme(scheme).canvas)
        }.buttonStyle(.borderedProminent)
    }

    private func bubble(_ words: String, mine: Bool, theme: Theme) -> some View {
        let color = chat == .packing ? AvatarColor.ink : chat.face.color
        return Text(verbatim: words)
            .foregroundStyle(mine ? color.words(scheme) : theme.text)
            .padding(.horizontal, 15).padding(.vertical, 10)
            .background(mine ? color.fill(scheme) : theme.bubble, in: .rect(cornerRadius: 21))
            .padding(mine ? .leading : .trailing, 32)
            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }

    private var composer: some View {
        let theme = Theme(scheme)
        let draft = crew.drafts[chat, default: ""]
        let canSend = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !working
        return VStack(alignment: .leading, spacing: 8) {
            if draft.isEmpty && !typing && !working && !(chat == .trips && crew.stay == .deciding)
                && !lines.contains(.me(crew.suggestion(chat))) {
                let prompt = crew.suggestion(chat)
                Button { crew.ask(chat, words: prompt) } label: {
                    Text(prompt).font(.subheadline)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(theme.bubble, in: Capsule())
                        .frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            HStack(alignment: .bottom) {
                TextField("Ask about Lisbon", text: Binding(
                    get: { crew.drafts[chat] ?? "" }, set: { crew.drafts[chat] = $0 }
                ), axis: .vertical)
                    .lineLimit(1...4).focused($typing)
                    .padding(.leading, 16).padding(.vertical, 12)
                Button("Send", systemImage: "arrow.up.circle.fill") { crew.ask(chat, words: draft) }
                    .labelStyle(.iconOnly).font(.system(size: 33))
                    .frame(width: 44, height: 48)
                    .disabled(!canSend)
                    .opacity(canSend ? 1 : 0.3)
            }
            .padding(.trailing, 3)
            .floating(in: .rect(cornerRadius: 24), theme: theme, glass: true)
        }
        .frame(maxWidth: 570).padding(.horizontal, 16).padding(.bottom, 8)
    }
}
