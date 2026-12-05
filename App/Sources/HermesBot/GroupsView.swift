import HermesBotUI
import HermesKit
import SwiftUI

/// The faces of a group's bots, overlapping in a row: three at most, then how many more.
struct GroupFaces: View {
    let looks: [AvatarLook]
    var size: CGFloat = 24
    /// What the faces sit on, for the ring that parts one from the next.
    let ground: Color
    var isWorking = false
    @Environment(\.colorScheme) private var scheme

    static let most = 3

    var body: some View {
        let theme = Theme(scheme)
        let shown = Array(looks.prefix(Self.most))
        let more = looks.count - shown.count
        HStack(spacing: -size * 0.3) {
            ForEach(Array(shown.enumerated()), id: \.offset) { index, look in
                BotAvatar(look, size: size, isWorking: isWorking && index == 0)
                    .background(Circle().fill(ground).padding(-1.5))
                    .zIndex(Double(shown.count - index))
            }
            if more > 0 {
                Text("+\(more)")
                    .font(.system(size: size * 0.42, weight: .medium))
                    .foregroundStyle(theme.secondaryText)
                    .frame(width: size, height: size)
                    .background(theme.raised, in: Circle())
                    .overlay(Circle().strokeBorder(theme.hairline))
                    .background(Circle().fill(ground).padding(-1.5))
            }
        }
        .accessibilityHidden(true)
    }
}

/// The same faces gathered into the slot a bot's face has, in a row and in the rail: two on
/// a slant, three in a triangle, four in a square, and past four three with how many more.
struct GroupCluster: View {
    let looks: [AvatarLook]
    let ground: Color
    /// The side of the square the faces are gathered into.
    var side: CGFloat = 44
    @Environment(\.colorScheme) private var scheme

    /// Where each face's centre is, as parts of the side, and how big a face is beside it.
    static func places(for count: Int) -> (size: CGFloat, at: [CGPoint]) {
        switch count {
        case ...1: (0.82, [CGPoint(x: 0.5, y: 0.5)])
        case 2: (0.58, [CGPoint(x: 0.31, y: 0.31), CGPoint(x: 0.69, y: 0.69)])
        case 3: (0.5, [CGPoint(x: 0.5, y: 0.26), CGPoint(x: 0.25, y: 0.72), CGPoint(x: 0.75, y: 0.72)])
        default: (0.48, [CGPoint(x: 0.25, y: 0.25), CGPoint(x: 0.75, y: 0.25), CGPoint(x: 0.25, y: 0.75), CGPoint(x: 0.75, y: 0.75)])
        }
    }

    var body: some View {
        let theme = Theme(scheme)
        let shown = Array(looks.prefix(looks.count > 4 ? 3 : 4))
        let more = looks.count - shown.count
        let (part, places) = Self.places(for: shown.count + (more > 0 ? 1 : 0))
        let size = (side * part).rounded()
        ZStack {
            // None of its bots is on the gateway any more: a plain mark, not an empty slot.
            if looks.isEmpty {
                Image(systemName: "person.2")
                    .font(.system(size: side * 0.36))
                    .foregroundStyle(theme.secondaryText)
            }
            ForEach(Array(shown.enumerated()), id: \.offset) { index, look in
                BotAvatar(look, size: size)
                    .background(Circle().fill(ground).padding(-1))
                    .position(x: places[index].x * side, y: places[index].y * side)
            }
            if more > 0, let last = places.last {
                Text("+\(more)")
                    .font(.system(size: max(8, size * 0.42), weight: .medium))
                    .foregroundStyle(theme.secondaryText)
                    .frame(width: size, height: size)
                    .background(theme.raised, in: Circle())
                    .overlay(Circle().strokeBorder(theme.hairline))
                    .position(x: last.x * side, y: last.y * side)
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

/// A group chat's row in the roster.
struct GroupRow: View {
    let group: GroupChat
    let looks: [AvatarLook]
    let preview: String
    let isUnread: Bool
    let isWorking: Bool
    let isSelected: Bool
    let select: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        Button(action: select) {
            HStack(spacing: 9) {
                // The faces sit where a bot's face does, so groups line up with the bots.
                // Lit rows sit on the surface colour, the rest on the sidebar's.
                GroupCluster(looks: looks, ground: isSelected ? theme.surface : theme.sidebar, side: 38)
                    .frame(width: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: ShownText.visible(group.name, oneLine: true))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(theme.text)
                    if !preview.isEmpty {
                        Text(verbatim: preview)
                            .font(.system(size: 13))
                            .foregroundStyle(theme.secondaryText)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                if isUnread {
                    Circle().fill(theme.unread).frame(width: 8, height: 8)
                        .accessibilityLabel("Unread")
                }
            }
            .padding(.leading, 11)
            .padding(.trailing, 10)
            .frame(height: 58)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(theme.surface.opacity(isSelected ? 1 : isHovered ? 0.55 : 0))
                    .animation(.easeOut(duration: 0.15), value: isHovered)
            }
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("\(group.name), group chat\(isUnread ? ", unread" : "")")
    }
}

/// A group chat in the rail of faces.
struct GroupRailFace: View {
    let group: GroupChat
    let looks: [AvatarLook]
    let isUnread: Bool
    let isSelected: Bool
    let select: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        Button(action: select) {
            GroupCluster(looks: looks, ground: isSelected ? theme.surface : theme.sidebar)
                .overlay(alignment: .bottomTrailing) {
                    if isUnread {
                        Circle().fill(theme.unread).frame(width: 9, height: 9)
                            .overlay(Circle().strokeBorder(theme.sidebar, lineWidth: 1.5))
                            .offset(x: 1, y: 1)
                            .accessibilityLabel("Unread")
                    }
                }
                .frame(width: 56, height: 56)
                .background {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(theme.surface.opacity(isSelected ? 1 : isHovered ? 0.55 : 0))
                        .animation(.easeOut(duration: 0.15), value: isHovered)
                }
                .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(group.name)
        .accessibilityLabel("\(group.name), group chat")
    }
}

/// The group's faces and name, floating over the top of its chat.
struct GroupPill: View {
    let group: GroupChat
    let looks: [AvatarLook]
    var isHovered = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        HStack(spacing: 8) {
            GroupFaces(looks: looks, size: 22, ground: isHovered ? theme.controlHover : theme.control)
            Text(verbatim: ShownText.visible(group.name, oneLine: true))
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(theme.text)
                .lineLimit(1)
            if isHovered {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.secondaryText)
                    .transition(.opacity.combined(with: .move(edge: .leading)))
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 14)
        .frame(height: 38)
        // As wide as its name, up to a point: a long one is cut short.
        .frame(maxWidth: 380)
        .fixedSize(horizontal: true, vertical: false)
        .background(isHovered ? theme.controlHover : theme.control, in: Capsule())
        .overlay(Capsule().strokeBorder(theme.hairline))
        .shadow(color: theme.floatShadow, radius: 6, y: 2)
    }
}

/// A group chat: what the person and its bots have said, and the box to say more.
struct GroupChatView: View {
    let group: GroupChat
    let roster: RosterModel
    @State private var composerHeight: CGFloat = 62
    /// The lit row of the menu of bots to name, and what was typed when it was closed.
    @State private var mentionChoice = 0
    @State private var mentionClosedFor: String?
    /// Where the caret is in the box: the menu of bots is for a name typed at its end.
    @State private var caret: TextSelection?
    /// The field for finding words in this group is open, with what is typed in it and the
    /// find gone to, as in a bot's chat.
    @State private var isFinding = false
    @State private var findQuery = ""
    @State private var currentFind: ChatFind.Match?
    @State private var findJumps = 0
    @State private var paste = GroupPaste()
    @FocusState private var isTyping: Bool
    @AppStorage(TextZoom.key) private var zoom = 1.0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isCovered) private var isCovered

    private var room: GroupRoom { roster.room(for: group) }

    private func look(of memberID: String) -> AvatarLook? {
        group.members.first { $0.id == memberID }.flatMap { roster.bot(in: $0) }.map { roster.look(for: $0) }
    }

    private func name(of memberID: String) -> String {
        group.members.first { $0.id == memberID }.map { roster.name(of: $0) } ?? memberID
    }

    var body: some View {
        let theme = Theme(scheme)
        let room = room
        let items = room.items
        let finds = isFinding ? finds(in: items) : []
        GeometryReader { pane in
            ScrollViewReader { scroller in
            ScrollView {
                VStack(spacing: 14) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        row(item, after: index > 0 ? items[index - 1] : nil, theme)
                            .id(item.id)
                    }
                    ForEach(room.status.approvals) { approval in
                        GroupApprovalCard(
                            approval: approval, name: name(of: approval.memberID), look: look(of: approval.memberID),
                            isAnswering: room.answering.contains(approval.id)
                        ) { allow in
                            roster.answer(approval, in: group, allow: allow)
                        }
                        .disabled(isCovered)
                    }
                    // Who is at work, one line each, while nothing is asked of the person.
                    if room.status.approvals.isEmpty {
                        ForEach(room.status.work.filter { $0.status != "queued" }, id: \.memberID) { work in
                            WorkingMark(look(of: work.memberID), status: workingText(work, isStopping: room.isStopping))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.leading, 6)
                                .padding(.top, 4)
                        }
                        // Those whose turn has not come: one quiet line, not a mark each.
                        let queued = room.status.work.filter { $0.status == "queued" }.map { name(of: $0.memberID) }
                        if !queued.isEmpty, !room.isStopping {
                            Text("\(queued.formatted(.list(type: .and))) \(queued.count == 1 ? "is" : "are") waiting for a turn")
                                .font(.system(size: 12))
                                .foregroundStyle(theme.secondaryText)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.leading, 10)
                        }
                    }
                    if let problem = room.problem {
                        Text(problem)
                            .font(.system(size: 13))
                            .foregroundStyle(theme.secondaryText)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 320)
                            .padding(.top, 4)
                    }
                }
                .frame(maxWidth: 960)
                .padding(.horizontal, 24)
                .padding(.top, 72)
                .padding(.bottom, composerHeight + 46)
                .frame(maxWidth: .infinity, minHeight: pane.size.height, alignment: .top)
            }
            .defaultScrollAnchor(.bottom)
            // What scrolls up under the group's name fades out before it gets there.
            .overlay(alignment: .top) {
                LinearGradient(colors: [theme.canvas, theme.canvas.opacity(0)], startPoint: UnitPoint(x: 0.5, y: 0.45), endPoint: .bottom)
                    .frame(height: ChatView.fade)
                    .allowsHitTesting(false)
            }
            // Typing goes to the newest find, and each step brings its find into sight.
            .onChange(of: findQuery) {
                currentFind = self.finds(in: room.items).last
                findJumps += 1
            }
            .onChange(of: findJumps) {
                guard let find = currentFind else { return }
                // To the part of the message the find is in, as in a bot's chat: a long
                // reply centred in the pane can have its find out of sight.
                var blocks: [StyledBlock]?
                if case .member(_, _, _, let said, _)? = room.items.first(where: { $0.id == find.item }) { blocks = said }
                let stretch = blocks.flatMap { ChatView.stretches(of: Mentions.drawn($0, roster.mentionBook(in: group))).first { $0.blocks.contains { $0.id == find.block } } }
                withAnimation(.easeOut(duration: 0.2)) {
                    if let stretch {
                        scroller.scrollTo(ChatView.partID(find.item, stretch.id), anchor: .center)
                    } else {
                        scroller.scrollTo(find.item, anchor: .center)
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                if isFinding {
                    FindBar(
                        query: $findQuery, count: finds.count,
                        place: currentFind.flatMap { finds.firstIndex(of: $0) },
                        asks: room.findAsks,
                        step: {
                            currentFind = ChatFind.step($0, from: currentFind, in: finds)
                            findJumps += 1
                        },
                        close: closeFind
                    )
                    .transition(.opacity)
                    // Beside the group's name where there is room, under it where not.
                    .padding(.top, (pane.size.width - 320) / 2 >= FindBar.width + 32 ? 10 : 56)
                    .padding(.trailing, 16)
                }
            }
            }
            // Files dropped anywhere on the group go in the message box.
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                guard room.phase == .loaded, canAttach(in: room) else { return false }
                // Their places are held from the drop, so Send waits for them.
                let held = room.expect(providers.count)
                let dropped = DroppedFiles()
                let all = DispatchGroup()
                for provider in providers {
                    all.enter()
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in
                        if let url { dropped.add(url) }
                        all.leave()
                    }
                }
                all.notify(queue: .main) { room.attach(dropped.urls, held: held) }
                return true
            }
        }
        .overlay {
            switch room.phase {
            case .loaded:
                if items.isEmpty, room.status.work.isEmpty {
                    VStack(spacing: 10) {
                        GroupFaces(looks: group.members.compactMap { look(of: $0.id) }, size: 40, ground: theme.canvas)
                        Text("Say something to \(roster.memberNames(of: group)).")
                            .font(.system(size: 13))
                            .foregroundStyle(theme.secondaryText)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 320)
                    }
                    .padding(.bottom, composerHeight)
                }
            case .loading:
                ProgressView().controlSize(.small)
            case .failed(let problem):
                VStack(spacing: 8) {
                    Text(problem)
                        .font(.system(size: 13))
                        .foregroundStyle(theme.secondaryText)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                    Button("Try Again") {
                        room.phase = .loading
                        roster.read(group)
                    }
                    .controlSize(.small)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if room.phase == .loaded, !roster.runsGroups {
                // The gateway holds the group and is not running its bots: read, not said in.
                Text("This gateway isn't running group chats just now, so nothing can be said here.")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { composerHeight = $0 }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 22)
            } else if room.phase == .loaded {
                composer(room, theme)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { composerHeight = $0 }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
            }
        }
        .onAppear {
            isTyping = true
            // A paste of files or a picture goes in the box as what is attached.
            paste.take = { pasteFiles(into: room) }
            paste.isOn = !isCovered
            paste.start()
        }
        .onDisappear { paste.stop() }
        .onChange(of: isCovered) {
            paste.isOn = !isCovered
            if !isCovered { isTyping = true }
        }
        .onChange(of: room.lastSeq) { roster.looked(at: group) }
        .onChange(of: room.findAsks) { if room.phase == .loaded { isFinding = true } }
    }

    /// Files can go with what is said here: the gateway takes them, and there is room.
    private func canAttach(in room: GroupRoom) -> Bool {
        roster.runsGroups && roster.groupState.support?.takesFiles == true && room.canAttach
    }

    private func pick(for room: GroupRoom) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Attach"
        panel.message = "Choose files to send to \(group.name)"
        if panel.runModal() == .OK { room.attach(panel.urls) }
    }

    /// What is on the pasteboard, if it is files or a picture and not words.
    private func pasteFiles(into room: GroupRoom) -> Bool {
        guard isTyping, canAttach(in: room) else { return false }
        let board = NSPasteboard.general
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            room.attach(urls)
            return true
        }
        guard board.string(forType: .string) == nil else { return false }
        if let picture = board.data(forType: .png) ?? board.data(forType: .tiff) {
            room.attach(picture: picture)
            return true
        }
        return false
    }

    /// What a bot at work is doing: the tool it is using where the gateway says, as its name.
    private func workingText(_ work: GroupStatus.Work, isStopping: Bool) -> String {
        if isStopping || work.status == "stopping" { return "Stopping…" }
        let name = name(of: work.memberID)
        guard let tool = work.tool, !tool.isEmpty else { return "\(name) is working…" }
        return "\(name) · \(ShownText.visible(tool, oneLine: true))…"
    }

    @ViewBuilder
    private func row(_ item: GroupItem, after previous: GroupItem?, _ theme: Theme) -> some View {
        switch item {
        case .date(let date):
            Text(ChatDate.text(for: date))
                .font(.system(size: 12))
                .foregroundStyle(theme.secondaryText)
                .padding(.top, 14)
                .padding(.bottom, 6)
        case .line(_, let text):
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(theme.secondaryText)
                .lineLimit(1)
        case .person(let id, let text, let files, let picked, let going):
            let notSaid = going == .unsure || going == .refused
            VStack(alignment: .trailing, spacing: 4) {
                // What went with it, above the words: as the log has them, or as picked
                // while they are on their way.
                ForEach(files) { file in
                    GroupFileView(source: .said(file, event: id), group: group, roster: roster, isOwn: true)
                }
                ForEach(picked) { file in
                    GroupFileView(source: .picked(file), group: group, roster: roster, isOwn: true)
                        .opacity(0.6)
                }
                if !text.isEmpty {
                    WithActions(text: text, isLeading: false, reactionPicker: .constant(nil)) {
                        GroupBubble(id: id, anchor: item.id, blocks: marked([StyledBlock(id: 0, kind: .paragraph, raw: text, text: AttributedString(text))], in: item.id),
                                    zoom: TextZoom.clamped(zoom), roster: roster)
                            .background(theme.sentBubble, in: RoundedRectangle(cornerRadius: 18))
                            .frame(maxWidth: 560, alignment: .trailing)
                            .opacity(going == .sending || notSaid ? 0.6 : 1)
                    }
                }
                // One that did not go, or may not have: asked again under the same id, so it
                // is said once, or taken out.
                if notSaid {
                    HStack(spacing: 6) {
                        Text(going == .unsure ? "May not have been sent" : "Not sent")
                        Text("·")
                        // Nothing to try where the gateway is not running the group's bots.
                        if roster.runsGroups {
                            Button("Try Again") { roster.deliver(id, in: group) }
                            Text("·")
                        }
                        Button("Remove") { roster.discard(id, in: group) }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
                    .padding(.trailing, 4)
                }
            }
        case .paused(_, let discussion, let isOpen):
            // The bots stopped at Hermes's cap on talking among themselves. They go on only
            // when asked, and only while nothing has been said or stopped since.
            HStack(spacing: 6) {
                Text("Paused")
                if isOpen, roster.runsGroups, roster.groupState.support?.continues == true, !discussion.isEmpty {
                    Text("·")
                    Button("Continue") { roster.goOn(with: discussion, in: group) }
                        .disabled(room.continuing.contains(discussion))
                    Text("·")
                    Button("Stop") { roster.stop(group) }
                        .disabled(room.isStopping)
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(theme.secondaryText)
            .disabled(isCovered)
        case .member(let id, let memberID, let text, let blocks, let files):
            // Whose it is, said once for a run of one bot's messages; and who it is said to,
            // where it opens by naming another of the group's bots.
            let said = GroupMention.addressed(by: text, in: group, from: memberID)
            // The one before it is the same bot's, and this one is said to no one by name.
            let follows: Bool = { if case .member(_, let before, _, _, _)? = previous { before == memberID && said == nil } else { false } }()
            VStack(alignment: .leading, spacing: 5) {
                if !follows {
                    HStack(spacing: 5) {
                        ToBot(id: group.members.first { $0.id == memberID }.flatMap { roster.bot(in: $0) }?.id, roster: roster) {
                            if let look = look(of: memberID) { BotAvatar(look, size: 16) }
                            Text(verbatim: ShownText.visible(name(of: memberID), oneLine: true))
                                .foregroundStyle(theme.text)
                        }
                        if let said {
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9, weight: .medium))
                                .accessibilityLabel("to")
                            Text(verbatim: ShownText.visible(roster.name(of: said), oneLine: true))
                        }
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
                    .padding(.leading, 4)
                }
                if !text.isEmpty {
                    WithActions(text: text, isLeading: true, reactionPicker: .constant(nil)) {
                        GroupBubble(id: id, anchor: item.id, blocks: marked(blocks, in: item.id), zoom: TextZoom.clamped(zoom), roster: roster)
                            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 15))
                            .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(theme.bubbleEdge))
                            .frame(maxWidth: 560, alignment: .leading)
                    }
                }
                // What it handed over, under its words.
                ForEach(files) { file in
                    GroupFileView(source: .said(file, event: id), group: group, roster: roster, from: ShownText.visible(name(of: memberID), oneLine: true))
                        .padding(.leading, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, follows ? -8 : 0)
            .accessibilityElement(children: .combine)
        }
    }

    /// A message's blocks as they are shown, a bot's name where its handle was written,
    /// with what Find found in them marked.
    private func marked(_ blocks: [StyledBlock], in item: String) -> [StyledBlock] {
        let shown = Mentions.drawn(blocks, roster.mentionBook(in: group))
        return isFinding ? ChatFind.marked(shown, in: item, query: findQuery, current: currentFind, theme: Theme(scheme)) : shown
    }

    /// Every find in what the group has on screen, from the top down. Dates, the quiet
    /// lines and files are not looked through.
    private func finds(in items: [GroupItem]) -> [ChatFind.Match] {
        ChatFind.matches(of: findQuery, in: items.compactMap { item in
            switch item {
            case .person(_, let text, _, _, _) where !text.isEmpty:
                (item.id, Mentions.drawn([StyledBlock(id: 0, kind: .paragraph, raw: text, text: AttributedString(text))], roster.mentionBook(in: group)))
            case .member(_, _, let text, let blocks, _) where !text.isEmpty:
                (item.id, Mentions.drawn(blocks, roster.mentionBook(in: group)))
            default: nil
            }
        })
    }

    private func closeFind() {
        isFinding = false
        findQuery = ""
        currentFind = nil
        isTyping = true
    }

    /// The bots that answer to the name being typed after an @, or none when no name is.
    private func mentions(in draft: String) -> [String] {
        // Not under a panel, as a bot's slash menu is not.
        guard !isCovered, draft != mentionClosedFor, caretIsAtEnd(of: draft), let typed = GroupMention.typing(in: draft) else { return [] }
        return GroupMention.choices(for: typed, in: group) { roster.name(of: $0) }
    }

    /// The caret stands at the end of the box with nothing selected, or is not known.
    private func caretIsAtEnd(of draft: String) -> Bool {
        guard let caret else { return true }
        guard case .selection(let range) = caret.indices else { return false }
        return range.isEmpty && range.lowerBound == draft.endIndex
    }

    private func choose(_ handle: String, in room: GroupRoom) {
        room.draft = GroupMention.finish(room.draft, with: handle)
        mentionChoice = 0
        // The caret goes after the name and its space, to go on typing: the box keeps its
        // own caret, which would otherwise stay where the @ was.
        caret = TextSelection(insertionPoint: room.draft.endIndex)
        isTyping = true
    }

    private func composer(_ room: GroupRoom, _ theme: Theme) -> some View {
        @Bindable var room = room
        // Something to send: words, or files all read in.
        // While a file is still being read nothing goes, so Send does not offer to.
        let hasWords = room.filesBeingRead == 0 && (!room.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !room.attachments.isEmpty)
        let canStop = room.status.isWorking && !hasWords
        let mentions = mentions(in: room.draft)
        let lit = min(mentionChoice, max(0, mentions.count - 1))
        return VStack(spacing: 8) {
            if !mentions.isEmpty {
                MentionMenu(
                    handles: mentions, lit: lit,
                    look: { handle in group.members.first { $0.handle == handle }.flatMap { look(of: $0.id) } },
                    name: { handle in group.members.first { $0.handle == handle }.map { roster.name(of: $0) } ?? "Everyone" },
                    light: { mentionChoice = $0 }
                ) { choose($0, in: room) }
            }
            box(room, hasWords: hasWords, canStop: canStop, mentions: mentions, lit: lit, theme)
        }
        .frame(maxWidth: 960)
        .onChange(of: room.draft) {
            mentionChoice = 0
            if room.draft != mentionClosedFor { mentionClosedFor = nil }
        }
    }

    private func box(_ room: GroupRoom, hasWords: Bool, canStop: Bool, mentions: [String], lit: Int, _ theme: Theme) -> some View {
        @Bindable var room = room
        return VStack(alignment: .leading, spacing: 0) {
        if !room.attachments.isEmpty || room.attachProblem != nil {
            VStack(alignment: .leading, spacing: 6) {
                if !room.attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(room.attachments) { file in
                                PickedChip(file: file) { room.attachments.removeAll { $0.id == file.id } }
                            }
                        }
                    }
                }
                if let problem = room.attachProblem {
                    Text(problem)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryText)
                }
            }
            .padding(.top, 12)
            .padding(.horizontal, 6)
        }
        HStack(alignment: .bottom, spacing: 8) {
            if roster.groupState.support?.takesFiles == true {
                let canAttach = canAttach(in: room)
                WhenHovered { isHovered in
                    Button { pick(for: room) } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(isHovered ? theme.text : theme.secondaryText)
                            .frame(width: 30, height: 30)
                            .background(theme.hover.opacity(isHovered ? 1 : 0), in: Circle())
                            .background(theme.hover, in: Circle())
                            .contentShape(Circle())
                            .opacity(canAttach ? 1 : 0.4)
                    }
                }
                .buttonStyle(.plain)
                .disabled(!canAttach || isCovered)
                .help("Attach files")
                .accessibilityLabel("Attach files")
                .padding(.bottom, 8)
            }
            TextField("Message \(group.name)", text: $room.draft, selection: $caret, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .foregroundStyle(theme.text)
                .lineLimit(1...10)
                .focused($isTyping)
                .padding(.vertical, 14)
                .onKeyPress(.return, phases: .down) { press in
                    // Only Return alone sends or chooses: with Shift it is a new line, as in a
                    // bot's chat, and with Option or Command it is the box's own.
                    guard press.modifiers.subtracting([.numericPad, .function]).isEmpty else { return .ignored }
                    // With the menu of bots up, Return names the lit one.
                    if !mentions.isEmpty {
                        choose(mentions[lit], in: room)
                        return .handled
                    }
                    // A panel over the chat takes Return for itself.
                    guard !isCovered else { return .ignored }
                    roster.send(in: group)
                    return .handled
                }
                // The menu takes these keys only as they are: with Shift, Option or Command
                // they are the box's own (a selection, a jump to the start).
                .onKeyPress(keys: [.tab, .upArrow, .downArrow, .escape], phases: [.down, .repeat]) { press in
                    guard !mentions.isEmpty, press.modifiers.subtracting([.numericPad, .function]).isEmpty else { return .ignored }
                    switch press.key {
                    case .tab: choose(mentions[lit], in: room)
                    case .upArrow: mentionChoice = (lit - 1 + mentions.count) % mentions.count
                    case .downArrow: mentionChoice = (lit + 1) % mentions.count
                    default: mentionClosedFor = room.draft
                    }
                    return .handled
                }
            WhenHovered { isHovered in
                Button {
                    if canStop { roster.stop(group) } else { roster.send(in: group) }
                } label: {
                    Image(systemName: canStop ? "stop.fill" : "arrow.up")
                        .font(.system(size: canStop ? 10 : 14, weight: .bold))
                        .foregroundStyle(theme.canvas)
                        .frame(width: 30, height: 30)
                        .background(theme.text.opacity(isHovered ? 0.82 : 1), in: Circle())
                        .contentShape(Circle())
                }
            }
            .buttonStyle(.plain)
            .disabled(isCovered || (canStop ? room.isStopping : !hasWords))
            .opacity(!canStop && !hasWords ? 0.35 : 1)
            .accessibilityLabel(canStop ? "Stop" : "Send message")
            .help(canStop ? "Stop" : "Send")
            .padding(.bottom, 8)
        }
        }
        .padding(.leading, roster.groupState.support?.takesFiles == true ? 8 : 18)
        .padding(.trailing, 8)
        .frame(minHeight: 46)
        .background(theme.composer, in: RoundedRectangle(cornerRadius: 23))
        .overlay(RoundedRectangle(cornerRadius: 23).strokeBorder(theme.hairline))
    }
}

/// The bots to name with an @ (a group's, or the other bots in a bot's own chat), docked on the message box as the slash menu is on
/// a bot's: a face, the name and the handle. No hint on the lit row: it says itself.
struct MentionMenu: View {
    /// How tall it is with this many rows, for floating it over a message box.
    static func height(rows: Int) -> CGFloat { CGFloat(rows) * 34 + 12 }

    let handles: [String]
    let lit: Int
    let look: (String) -> AvatarLook?
    let name: (String) -> String
    let light: (Int) -> Void
    let choose: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(spacing: 0) {
            ForEach(Array(handles.enumerated()), id: \.element) { index, handle in
                Button { choose(handle) } label: {
                    HStack(spacing: 9) {
                        Group {
                            if let look = look(handle) {
                                BotAvatar(look, size: 20)
                            } else {
                                Image(systemName: "person.2")
                                    .font(.system(size: 11))
                                    .foregroundStyle(theme.secondaryText)
                            }
                        }
                        .frame(width: 22, height: 22)
                        Text(verbatim: ShownText.visible(name(handle), oneLine: true))
                            .font(.system(size: 13.5))
                            .foregroundStyle(theme.text)
                        Text(verbatim: "@\(handle)")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                        Spacer(minLength: 0)
                    }
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(theme.hover.opacity(index == lit ? 1 : 0), in: RoundedRectangle(cornerRadius: 9))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onContinuousHover { phase in
                    // Lit by the pointer once it moves: one resting where the menu opens lights nothing.
                    if case .active = phase, index != lit { light(index) }
                }
                .accessibilityLabel("\(name(handle)), @\(handle)")
            }
        }
        .padding(6)
        .background(theme.control, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.hairline))
        .shadow(color: theme.floatShadow, radius: 12, y: 4)
        .frame(maxWidth: 360)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What a bot said in a group, laid out as a reply is.
private struct GroupBubble: View {
    let id: String
    /// The row's id, which each part of the message is named from for Find to scroll to.
    let anchor: String
    let blocks: [StyledBlock]
    let zoom: CGFloat
    let roster: RosterModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        // Its blocks come with each handle already drawn as the bot it names in this group.
        let stretches = ChatView.stretches(of: blocks)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(stretches.enumerated()), id: \.element.id) { index, stretch in
                ReplyPart(blocks: stretch.blocks, flows: stretch.flows, zoom: zoom, isSettled: true,
                          itemID: "group-\(id)", target: nil, roster: roster, chat: nil)
                    .equatable()
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, index == 0 ? 0 : ChatView.gap(above: stretch.blocks[0].kind, below: stretches[index - 1].blocks.last!.kind) * zoom)
                    .id(ChatView.partID(anchor, stretch.id))
            }
        }
        .font(.system(size: 14 * zoom))
        .lineSpacing(4 * zoom)
        .foregroundStyle(theme.text)
        .textSelection(.enabled)
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
    }
}

/// Leave one of a group's bots asks for. A group takes only once or no, so those are the two.
private struct GroupApprovalCard: View {
    let approval: GroupApproval
    let name: String
    let look: AvatarLook?
    let isAnswering: Bool
    let answer: (Bool) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if let look { BotAvatar(look, size: 16) }
                Text(approval.command.isEmpty ? "\(name) asks leave" : "\(name) asks to run a command")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.text)
            }
            if !approval.command.isEmpty {
                ScrollView(.horizontal) {
                    Text(verbatim: ShownText.visible(approval.command, oneLine: false))
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(theme.text)
                        .textSelection(.enabled)
                        .padding(10)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.surface, in: RoundedRectangle(cornerRadius: 8))
            }
            if !approval.description.isEmpty {
                // All of it can be read before leave is given: it scrolls where it is long.
                ScrollView {
                    Text(verbatim: ShownText.visible(approval.description, oneLine: false))
                        .font(.system(size: 13))
                        .foregroundStyle(theme.secondaryText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
                .fixedSize(horizontal: false, vertical: true)
            }
            if !approval.canAllow {
                Text(approval.offersOnce
                    ? "This doesn't say what it would do, so leave can't be given for it here."
                    : "The gateway doesn't offer leave for this.")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
            }
            HStack(spacing: 8) {
                Spacer()
                if approval.offersDeny {
                    Button("Deny") { answer(false) }
                        .buttonStyle(PillButtonStyle(isPrimary: false))
                }
                // Leave is given only for what can be read here.
                if approval.canAllow {
                    Button("Allow once") { answer(true) }
                        .buttonStyle(PillButtonStyle(isPrimary: true))
                }
            }
            .disabled(isAnswering)
        }
        .padding(14)
        .frame(maxWidth: 560, alignment: .leading)
        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(theme.bubbleEdge))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// New Group Chat: a name and the bots to put in it.
struct NewGroupView: View {
    let roster: RosterModel
    let close: () -> Void
    @State private var name = ""
    @State private var picked: Set<Bot.ID> = []
    /// Who answers what names no bot. Everyone, as Hermes has a new group.
    @State private var lead = GroupLead.everyone
    @State private var problem: String?
    @State private var isCreating = false
    /// One id for this dialog's group, so trying again makes no second one.
    @State private var id = UUID().uuidString.lowercased()
    @FocusState private var isNaming: Bool
    @Environment(\.colorScheme) private var scheme

    private var canCreate: Bool {
        !isCreating && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (GroupSupport.fewestMembers...GroupSupport.mostMembers).contains(picked.count)
    }

    var body: some View {
        let theme = Theme(scheme)
        let bots = roster.seatableBots
        VStack(spacing: 0) {
            HStack {
                Text("New Group Chat")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(theme.text)
                Spacer()
                WhenHovered { isHovered in
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(isHovered ? theme.text : theme.secondaryText)
                            .frame(width: 28, height: 28)
                            .background(theme.hover.opacity(isHovered ? 1 : 0), in: Circle())
                            .contentShape(Circle())
                    }
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close")
                .disabled(isCreating)
            }
            .padding(.leading, 18)
            .padding(.trailing, 10)
            .frame(height: 52)
            theme.hairline.frame(height: 1)

            VStack(spacing: 0) {
                let chosen = bots.filter { picked.contains($0.id) }.map { roster.look(for: $0) }
                Group {
                    if chosen.isEmpty {
                        Circle().strokeBorder(theme.hairline, style: StrokeStyle(lineWidth: 1, dash: [4, 4])).frame(width: 48, height: 48)
                    } else {
                        GroupFaces(looks: chosen, size: 48, ground: theme.control)
                    }
                }
                .frame(height: 56)
                .padding(.top, 20)

                TextField("Name the group", text: $name)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(theme.text)
                    .multilineTextAlignment(.center)
                    .focused($isNaming)
                    .onSubmit(create)
                    .frame(height: 36)
                    .padding(.horizontal, 12)
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(theme.hairline))
                    .padding(.top, 18)

                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(bots) { bot in
                            let isIn = picked.contains(bot.id)
                            WhenHovered { isHovered in
                                Button {
                                    if isIn {
                                        picked.remove(bot.id)
                                        // A bot taken out again leads nothing.
                                        if lead == .bot(bot.id) { lead = .everyone }
                                    } else if picked.count < GroupSupport.mostMembers {
                                        picked.insert(bot.id)
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        BotAvatar(roster.look(for: bot), size: 26)
                                        Text(bot.title)
                                            .font(.system(size: 14))
                                            .foregroundStyle(theme.text)
                                            .lineLimit(1)
                                        Spacer(minLength: 0)
                                        Image(systemName: isIn ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 16))
                                            .foregroundStyle(isIn ? theme.unread : theme.secondaryText.opacity(0.6))
                                    }
                                    .padding(.horizontal, 10)
                                    .frame(height: 44)
                                    .background(theme.hover.opacity(isHovered ? 1 : 0), in: RoundedRectangle(cornerRadius: 9))
                                    .contentShape(Rectangle())
                                }
                            }
                            .buttonStyle(.plain)
                            .opacity(!isIn && picked.count >= GroupSupport.mostMembers ? 0.45 : 1)
                            .accessibilityLabel("\(bot.title), \(isIn ? "in the group" : "not in the group")")
                        }
                    }
                }
                .frame(maxHeight: 264)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 14)

                if roster.groupState.support?.setsRouting == true {
                    let seated = bots.filter { picked.contains($0.id) }
                    LeadMenu(
                        lead: lead, bots: seated.map { ($0.id, $0.title) },
                        offersAutomatic: roster.picksGroupLeads, help: "Who answers a message that names no bot"
                    ) { lead = $0 }
                        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 9))
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(theme.hairline))
                        .padding(.top, 10)
                }

                Text(problem ?? (bots.count < GroupSupport.fewestMembers
                    ? "A group needs two bots, and this gateway has one to put in it."
                    : "Two to six bots. A group's bots can't be changed once it is made."))
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 12)
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 18)
            .disabled(isCreating)

            theme.hairline.frame(height: 1)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: close)
                    .buttonStyle(PillButtonStyle(isPrimary: false))
                    .disabled(isCreating)
                Button(isCreating ? "Creating…" : "Create", action: create)
                    .buttonStyle(PillButtonStyle(isPrimary: true))
                    .disabled(!canCreate)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 14)
            .frame(height: 58)
        }
        .frame(width: 400)
        .background(theme.control, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(theme.hairline))
        .compositingGroup()
        .shadow(color: .black.opacity(0.25), radius: 30, y: 10)
        .task {
            try? await Task.sleep(for: .milliseconds(80))
            isNaming = true
        }
    }

    private func create() {
        guard canCreate else { return }
        isCreating = true
        problem = nil
        // In the roster's order, whatever order they were ticked in.
        let members = roster.seatableBots.filter { picked.contains($0.id) }
        Task {
            if let why = await roster.makeGroup(named: name.trimmingCharacters(in: .whitespacesAndNewlines), of: members, id: id, lead: lead) {
                problem = "Couldn't make the group. \(why)"
                isCreating = false
            } else {
                close()
            }
        }
    }
}

/// A group's details, beside its chat: its name, its bots, and deleting it.
struct GroupDetailsPanel: View {
    let group: GroupChat
    let roster: RosterModel
    let renameAsks: Int
    @Binding var renamesAnswered: Int
    let requestDelete: (GroupChat) -> Void
    let close: () -> Void
    @State private var name = ""
    @State private var problem: String?
    @State private var isOverName = false
    /// Who answers, chosen here and on its way to the gateway.
    @FocusState private var isNaming: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        let routing = routing
        ScrollView {
            VStack(spacing: 0) {
                GroupFaces(looks: group.members.compactMap { roster.bot(in: $0) }.map { roster.look(for: $0) }, size: 44, ground: theme.canvas)
                    .padding(.bottom, 12)
                TextField("Group name", text: $name)
                    .textFieldStyle(.plain)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(theme.text)
                    .multilineTextAlignment(.center)
                    .focused($isNaming)
                    .onSubmit { isNaming = false }
                    .onExitCommand {
                        name = group.name
                        isNaming = false
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(theme.bubble.opacity(isOverName || isNaming ? 1 : 0), in: RoundedRectangle(cornerRadius: 8))
                    .onHover { isOverName = $0 }
                    .padding(.horizontal, 6)
                    .accessibilityLabel("Group name")
                Text("\(group.members.count) bots")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
                    .padding(.top, 2)
                if let problem {
                    Text(problem)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                }

                heading("Bots", theme)
                card(theme) {
                    VStack(spacing: 0) {
                        ForEach(Array(group.members.enumerated()), id: \.element.id) { index, seat in
                            if index > 0 { theme.hairline.frame(height: 1).padding(.leading, 46) }
                            let bot = roster.bot(in: seat)
                            WhenHovered { isHovered in
                                Button {
                                    if let bot { roster.selectedID = bot.id }
                                } label: {
                                    HStack(spacing: 10) {
                                        if let bot { BotAvatar(roster.look(for: bot), size: 22) } else { Circle().fill(theme.surface).frame(width: 22, height: 22) }
                                        Text(verbatim: ShownText.visible(roster.name(of: seat), oneLine: true))
                                            .foregroundStyle(theme.text)
                                            .lineLimit(1)
                                        if routing == .lead(memberID: seat.id) {
                                            Text("· Lead")
                                                .foregroundStyle(theme.secondaryText)
                                        }
                                        Spacer(minLength: 8)
                                        Text(verbatim: "@\(seat.handle)")
                                            .foregroundStyle(theme.secondaryText)
                                            .lineLimit(1)
                                    }
                                    .font(.system(size: 13))
                                    .padding(.horizontal, 14)
                                    .frame(height: 40)
                                    .background(theme.hover.opacity(isHovered && bot != nil ? 1 : 0))
                                    .contentShape(Rectangle())
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(bot == nil)
                            .help(bot == nil ? "No longer on this gateway" : "Open \(roster.name(of: seat))'s chat")
                        }
                    }
                }
                Text("Write @ and a bot's handle to ask only that bot.")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
                    .padding(.top, 8)

                heading("Group", theme)
                card(theme) {
                  VStack(spacing: 0) {
                    if let routing, roster.groupState.support?.setsRouting == true {
                        LeadMenu(
                            lead: shownLead(routing), bots: group.members.map { ($0.id, roster.name(of: $0)) },
                            offersAutomatic: roster.room(for: group).status.canPickAutomatically || routing == .automatic,
                            help: "Who answers a message that names no bot"
                        ) { choose($0) }
                            .disabled(isSavingLead)
                        theme.hairline.frame(height: 1).padding(.leading, 14)
                    }
                    WhenHovered { isHovered in
                        Button { requestDelete(group) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "trash")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(theme.secondaryText)
                                    .frame(width: 16)
                                Text("Delete group")
                                    .foregroundStyle(theme.text)
                                Spacer(minLength: 0)
                            }
                            .font(.system(size: 13))
                            .padding(.horizontal, 14)
                            .frame(height: 40)
                            .background(theme.hover.opacity(isHovered ? 1 : 0))
                            .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                  }
                }
            }
            .padding(.horizontal, 13)
            .padding(.top, 60)
            .padding(.bottom, 20)
        }
        .overlay(alignment: .topTrailing) {
            WhenHovered { isHovered in
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.text)
                        .frame(width: 34, height: 34)
                        .background(isHovered ? theme.controlHover : theme.control, in: Circle())
                        .overlay(Circle().strokeBorder(theme.hairline))
                        .shadow(color: theme.floatShadow, radius: 6, y: 2)
                        .contentShape(Circle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close details")
            .help("Close")
            .padding(.top, 13)
            .padding(.trailing, 13)
        }
        .frame(width: DetailsPanel.width)
        .background(theme.canvas)
        .onAppear {
            name = group.name
            if renameAsks > renamesAnswered { startRenaming() }
        }
        .onChange(of: renameAsks) { if renameAsks > renamesAnswered { startRenaming() } }
        .onChange(of: group.name) { if !isNaming { name = group.name } }
        // Saved on Return, on leaving the field, and when the pane goes.
        .onChange(of: isNaming) { was, now in if was, !now { rename() } }
        .onDisappear { rename() }
    }

    /// Who answers, as the gateway last said, or as just chosen while that is being saved.
    private var routing: GroupRouting? { roster.room(for: group).leadBeingSaved ?? roster.room(for: group).status.settings?.routing }
    private var isSavingLead: Bool { roster.room(for: group).leadBeingSaved != nil }

    /// In the menu's terms, where a lead is named by its seat.
    private func shownLead(_ routing: GroupRouting) -> GroupLead {
        switch routing {
        case .everyone: .everyone
        case .automatic: .automatic
        case .lead(let member): .bot(member)
        }
    }

    /// Saves who answers, showing it at once and going back if it does not stay.
    private func choose(_ lead: GroupLead) {
        let wanted: GroupRouting = switch lead {
        case .everyone: .everyone
        case .automatic: .automatic
        case .bot(let seat): .lead(memberID: seat)
        }
        guard wanted != routing, !isSavingLead else { return }
        problem = nil
        Task { if let why = await roster.setRouting(wanted, in: group) { problem = why } }
    }

    private func startRenaming() {
        renamesAnswered = renameAsks
        isNaming = true
    }

    private func rename() {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard wanted != group.name else { return }
        guard !wanted.isEmpty else {
            name = group.name
            return
        }
        problem = nil
        Task {
            if let why = await roster.rename(group, to: wanted) {
                problem = "Couldn't rename the group. \(why)"
                name = group.name
            }
        }
    }

    private func heading(_ title: String, _ theme: Theme) -> some View {
        Text(title)
            .font(.system(size: 12))
            .foregroundStyle(theme.secondaryText)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 22)
            .padding(.bottom, 8)
            .padding(.leading, 6)
    }

    private func card(_ theme: Theme, @ViewBuilder content: () -> some View) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.bubbleEdge))
    }
}


/// Files dropped on a group, gathered as each arrives.
private final class DroppedFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var found: [URL] = []
    var urls: [URL] { lock.withLock { found } }
    func add(_ url: URL) { lock.withLock { found.append(url) } }
}


/// Who answers what is said in a group without naming a bot: a row with a menu, as a bot's
/// Reasoning is. Everyone, Hermes's own pick where it can make one, or one of the bots.
struct LeadMenu: View {
    let lead: GroupLead
    /// The bots that may lead, by what the choice names them with, and their names.
    let bots: [(id: String, name: String)]
    let offersAutomatic: Bool
    let help: String
    let choose: (GroupLead) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled

    private var title: String {
        switch lead {
        case .everyone: "Everyone"
        case .automatic: "Automatic"
        case .bot(let id): bots.first { $0.id == id }.map { ShownText.visible($0.name, oneLine: true) } ?? "Everyone"
        }
    }

    var body: some View {
        let theme = Theme(scheme)
        WhenHovered { isHovered in
            Menu {
                Toggle("Everyone", isOn: Binding(get: { lead == .everyone }, set: { if $0 { choose(.everyone) } }))
                if offersAutomatic {
                    Toggle("Automatic", isOn: Binding(get: { lead == .automatic }, set: { if $0 { choose(.automatic) } }))
                }
                if !bots.isEmpty {
                    Divider()
                    ForEach(bots, id: \.id) { bot in
                        Toggle(ShownText.visible(bot.name, oneLine: true), isOn: Binding(get: { lead == .bot(bot.id) }, set: { if $0 { choose(.bot(bot.id)) } }))
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    Text("Lead")
                        .foregroundStyle(theme.text)
                    Spacer(minLength: 8)
                    HStack(spacing: 5) {
                        Text(verbatim: title)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(theme.secondaryText)
                }
                .font(.system(size: 13))
                .padding(.horizontal, 14)
                .frame(height: 40)
                .background(theme.hover.opacity(isHovered && isEnabled ? 1 : 0))
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .accessibilityLabel("Lead")
            .accessibilityValue(title)
            .help(help)
        }
    }
}
