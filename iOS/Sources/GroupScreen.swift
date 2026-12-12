import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI
import UIKit

/// A group chat: what the person and its bots have said, with Back and the group's faces and
/// name floating over the top and the message box at the foot. Each bot's message is its own
/// bubble under its small face and name; the person's are theirs, in the neutral ink.
struct GroupScreen: View {
    let roster: RosterModel
    let group: GroupChat
    @State private var position = ScrollPosition(edge: .bottom)
    /// The words a long press was made on, while the sheet with Copy is up.
    @State private var held: HeldWords?
    /// The bar's foot and the message box's top, in `InlinePage.pane`.
    @State private var barBottom: CGFloat?
    @State private var boxTop: CGFloat?
    /// The bots to name stand over the box.
    @State private var namesShown = false
    /// The first thing said since the group was last read, which the NEW line goes above.
    @State private var new = GroupNewLine()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openBot) private var openBot
    @Environment(\.isWide) private var isWide

    private var room: GroupRoom { roster.room(for: group) }

    /// Where the chat is scrolled: how tall it is, the room it has, and how far from its end.
    private struct Place: Equatable {
        var height: CGFloat
        var room: CGFloat
        var fromEnd: CGFloat
        var shown: CGFloat
        var width: CGFloat
    }
    /// What keeps the chat where it was scrolled as its width changes.
    @State private var scrollPlace = ScrollPlace()

    var body: some View {
        let theme = Theme(scheme)
        let room = room
        let items = room.items
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if room.phase == .loaded {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if item.id == new.from { NewLine(size: 11) }
                        row(item, after: index > 0 ? items[index - 1] : nil, room, theme)
                            .keepsPlace(item.id, in: scrollPlace)
                    }
                    ForEach(room.status.approvals) { approval in
                        GroupApprovalCard(
                            approval: approval, name: roster.name(ofMember: approval.memberID, in: group),
                            look: roster.look(ofMember: approval.memberID, in: group),
                            isAnswering: room.answering.contains(approval.id)
                        ) { allow in
                            roster.answer(approval, in: group, allow: allow)
                        }
                        .bubbleWidth()
                    }
                    // Who is at work, one line each, while nothing is asked of the person.
                    if room.status.approvals.isEmpty {
                        ForEach(room.status.work.filter { $0.status != "queued" }, id: \.memberID) { work in
                            WorkingMark(roster.look(ofMember: work.memberID, in: group), status: roster.workLine(work, in: group, isStopping: room.isStopping))
                                .padding(.top, 4)
                        }
                        // Those whose turn has not come: one quiet line, not a mark each.
                        if let waiting = roster.turnLine(room.status, in: group), !room.isStopping {
                            Text(waiting)
                                .font(.system(size: 13))
                                .foregroundStyle(theme.secondaryText)
                                .lineLimit(2)
                                .padding(.leading, 4)
                        }
                    }
                    if let problem = room.problem {
                        Text(problem)
                            .font(.system(size: 14))
                            .foregroundStyle(theme.secondaryText)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .padding(.top, ChatHeader.contentGap)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .chatColumn()
            .coordinateSpace(name: ScrollPlace.space)
        }
        .defaultScrollAnchor(.bottom)
        // Under its bars, top and foot, as Apple's own apps blur what scrolls under glass.
        .scrollEdgeEffectStyle(.soft, for: .all)
        // Not while the bots to name stand over the box: the foot's blur would reach up
        // beside them as far as they go.
        .scrollEdgeEffectHidden(namesShown, for: .bottom)
        .scrollPosition($position)
        .scrollDismissesKeyboard(.interactively)
        .onScrollGeometryChange(for: Place.self) { geometry in
            Place(
                height: geometry.contentSize.height, room: geometry.containerSize.height,
                fromEnd: geometry.contentSize.height - geometry.contentOffset.y - geometry.contentInsets.top - geometry.containerSize.height,
                shown: geometry.contentOffset.y + geometry.contentInsets.top, width: geometry.containerSize.width)
        } action: { was, now in
            scrollPlace.scrolled(shown: now.shown, fromEnd: now.fromEnd, resized: was.width > 0 && was.width != now.width)
            // Wider or narrower: what was in sight is put back there.
            if scrollPlace.isMoving { return }
            // The end stays in sight as the chat grows and as the keyboard comes up, unless
            // the person has scrolled away from it. A scroll alone moves nothing.
            if was.height != now.height || was.room != now.room, was.fromEnd < 80, now.fromEnd > 1 {
                position.scrollTo(edge: .bottom)
            }
        }
        .onScrollPhaseChange { _, phase in if phase == .interacting { scrollPlace.letGo() } }
        .onAppear {
            scrollPlace.scroll = { if let y = $0 { position.scrollTo(y: y) } else { position.scrollTo(edge: .bottom) } }
            scrollPlace.ids = { Set(room.items.map(\.id)) }
            // Back from Chats beside the sidebar, where a group stays the one to come back to.
            if isWide { roster.groupBackInSight() }
        }
        .onDisappear { if isWide { roster.leftScreen(group) } }
        // What the person says goes to the end, where it shows.
        .onChange(of: room.items.last?.id) { _, _ in
            if case .person(_, _, _, _, let going)? = room.items.last, going == .sending {
                scrollPlace.letGo()
                position.scrollTo(edge: .bottom)
            }
        }
        .onChange(of: room.status.approvals.map(\.id)) { before, now in
            guard now.contains(where: { !before.contains($0) }) else { return }
            scrollPlace.letGo()
            withAnimation(.easeOut(duration: 0.2)) { position.scrollTo(edge: .bottom) }
        }
        .overlay { state(room, theme) }
        // Being deleted: nothing more can be said or changed in it, though Back still leaves.
        .disabled(roster.isDeleting(group))
        .safeAreaBar(edge: .top, spacing: 0) {
            bar(theme)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(InlinePage.pane)).maxY } action: { barBottom = $0 }
                .barBackdrop(.top)
        }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            Group {
                if room.phase == .loaded {
                if roster.runsGroups {
                    GroupComposer(group: group, room: room, roster: roster) { namesShown = $0 }
                        .onDisappear { namesShown = false }
                } else {
                    // The gateway holds the group and is not running its bots: read, not said in.
                    Text("This gateway isn't running group chats just now, so nothing can be said here.")
                        .font(.system(size: 14))
                        .foregroundStyle(theme.secondaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity)
                        .background(theme.canvas.ignoresSafeArea(edges: .bottom))
                }
                }
            }
            .disabled(roster.isDeleting(group))
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(InlinePage.pane)).minY } action: { boxTop = $0 }
            .barBackdrop(.bottom)
        }
        .coordinateSpace(name: InlinePage.pane)
        .heldActions($held, at: \.at, between: (barBottom, boxTop), height: { _ in CopySheet.height }) { CopySheet(text: $0.text, isPopover: isWide) }
        .background(theme.canvas.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        // A bot's name in a message leads to its chat.
        .environment(\.openURL, OpenURLAction { url in
            guard let id = Mentions.bot(of: url) else { return .systemAction }
            open(id)
            return .handled
        })
        .onChange(of: room.lastSeq) { roster.looked(at: group) }
        .onChange(of: roster.isReadSinceShown(group), initial: true) { new.place(in: group, of: roster) }
        .sensoryFeedback(.impact(weight: .medium), trigger: held) { _, now in now != nil }
    }

    /// Goes to a bot's chat, from its name. Not one no longer on the gateway.
    private func open(_ id: Bot.ID) {
        guard roster.bots.contains(where: { $0.id == id }) else { return }
        openBot?(id)
    }

    @ViewBuilder
    private func state(_ room: GroupRoom, _ theme: Theme) -> some View {
        switch room.phase {
        case .loaded:
            if room.items.isEmpty, room.status.work.isEmpty, room.status.approvals.isEmpty {
                VStack(spacing: 12) {
                    GroupFaces(looks: group.members.compactMap { roster.look(ofMember: $0.id, in: group) }, size: 52, ground: theme.canvas)
                    Text("Say something to \(group.members.map { roster.name(of: $0) }.formatted(.list(type: .and))).")
                        .font(.system(size: 15))
                        .foregroundStyle(theme.secondaryText)
                        .multilineTextAlignment(.center)
                }
                .padding(32)
            }
        case .loading:
            ProgressView()
        case .failed(let problem):
            VStack(spacing: 14) {
                Text(problem)
                    .font(.system(size: 15))
                    .foregroundStyle(theme.secondaryText)
                    .multilineTextAlignment(.center)
                Button("Try Again") {
                    room.phase = .loading
                    roster.read(group)
                }
                .buttonStyle(PrimaryButtonStyle())
                .frame(width: 180)
            }
            .padding(32)
        }
    }

    private func bar(_ theme: Theme) -> some View {
        ChatBar(back: { dismiss() }) {
            // A tap on the group's name shows its details.
            // Not while it is being deleted: its details could not be left until the answer.
            GroupNamePill(roster: roster, group: group)
                .disabled(roster.isDeleting(group))
        } trailing: {}
    }

    /// A message's words with each handle that names one of the group's bots drawn as that bot.
    private func drawn(_ blocks: [StyledBlock]) -> [StyledBlock] {
        guard blocks.contains(where: { $0.raw.contains("@") }) else { return blocks }
        return Mentions.drawn(blocks, roster.mentionBook(in: group))
    }

    @ViewBuilder
    private func row(_ item: GroupItem, after previous: GroupItem?, _ room: GroupRoom, _ theme: Theme) -> some View {
        switch item {
        case .date(let date):
            Text(ChatDate.text(for: date))
                .font(.system(size: 13))
                .foregroundStyle(theme.secondaryText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        case .line(_, let text):
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(theme.secondaryText)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .frame(maxWidth: .infinity)
        case .person(let id, let text, let files, let picked, let going):
            personRow(id: id, text: text, files: files, picked: picked, going: going, theme)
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
            .buttonStyle(QuietLinkStyle())
            .font(.system(size: 13))
            .foregroundStyle(theme.secondaryText)
            .frame(maxWidth: .infinity)
        case .member(let id, let memberID, let text, let blocks, let files):
            // Whose it is, said once for a run of one bot's messages; and who it is said to,
            // where it opens by naming another of the group's bots.
            let said = GroupMention.addressed(by: text, in: group, from: memberID)
            let follows = item.goesOn(from: previous, newFrom: new.from, in: group)
            let name = ShownText.visible(roster.name(ofMember: memberID, in: group), oneLine: true)
            VStack(alignment: .leading, spacing: 5) {
                if !follows {
                    let bot = group.members.first { $0.id == memberID }.flatMap { roster.bot(in: $0) }
                    HStack(spacing: 5) {
                        // A bot on this gateway: its name leads to its chat.
                        Button { if let bot { open(bot.id) } } label: {
                            HStack(spacing: 5) {
                                if let look = roster.look(ofMember: memberID, in: group) { BotAvatar(look, size: 16) }
                                Text(verbatim: name)
                                    .foregroundStyle(theme.text)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(bot == nil)
                        if let said {
                            Image(systemName: "arrow.right")
                                .font(.system(size: 10, weight: .medium))
                                .accessibilityLabel("to")
                            Text(verbatim: ShownText.visible(roster.name(of: said), oneLine: true))
                        }
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
                    .padding(.horizontal, 4)
                }
                if !text.isEmpty {
                    Reply(blocks: drawn(blocks), theme: theme, target: nil, roster: roster)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 20))
                        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(theme.bubbleEdge))
                        .contentShape(RoundedRectangle(cornerRadius: 20))
                        .holds { held = HeldWords(id: item.id, text: text, at: $0) }
                }
                // What it handed over, under its words.
                ForEach(files) { file in
                    GroupFileView(source: .said(file, event: id), group: group, roster: roster, from: name)
                }
            }
            .bubbleWidth()
            .padding(.trailing, 24)
            .padding(.top, follows ? -6 : 0)
        }
    }

    private func personRow(id: String, text: String, files: [GroupFile], picked: [PickedFile], going: GroupRoom.Going?, _ theme: Theme) -> some View {
        let notSaid = going == .unsure || going == .refused
        let ink = AvatarColor.ink
        return VStack(alignment: .trailing, spacing: 6) {
            // What went with it, above the words: as the log has them, or as picked while
            // they are on their way.
            ForEach(files) { file in
                GroupFileView(source: .said(file, event: id), group: group, roster: roster, isOwn: true)
            }
            ForEach(picked) { file in
                GroupFileView(source: .picked(file), group: group, roster: roster, isOwn: true)
                    .opacity(0.6)
            }
            if !text.isEmpty {
                // The handles of the group's bots drawn as the bots, once it is in the log; a
                // message still on its way shows as typed.
                Group {
                    if going == nil {
                        MentionText.text(drawn([StyledBlock(id: 0, kind: .paragraph, raw: text, text: AttributedString(text))])[0].text, size: 17, dark: scheme == .dark, bubble: .ink)
                    } else {
                        Text(verbatim: text)
                    }
                }
                .font(.system(size: 17))
                .foregroundStyle(ink.words(scheme))
                .tint(ink.words(scheme))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(ink.fill(scheme), in: RoundedRectangle(cornerRadius: 20))
                .opacity(going == .sending || notSaid ? 0.6 : 1)
                .holds { held = HeldWords(id: "person-\(id)", text: text, at: $0) }
            }
            // One that did not go, or may not have: asked again under the same id, so it is
            // said once, or taken out.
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
                .buttonStyle(QuietLinkStyle())
                .font(.system(size: 13))
                .foregroundStyle(theme.secondaryText)
                .padding(.trailing, 4)
            }
        }
        .bubbleWidth(.trailing)
        .padding(.leading, 56)
    }
}

/// Words a long press was made on, for the sheet with Copy.
struct HeldWords: Identifiable, Equatable {
    let id: String
    let text: String
    /// Where it is in the chat, in the wide layout.
    var at: CGRect = .zero
}

/// What a long press offers in a group: Copy, in the look of a chat's sheet of actions.
/// Hermes keeps no reactions for a group's messages, and a group has no Retry or Undo here.
struct CopySheet: View {
    let text: String
    var isPopover = false
    static let height: CGFloat = 36 + 54
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let theme = Theme(scheme)
        Button {
            dismiss()
            UIPasteboard.general.string = text
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 17))
                    .frame(width: 24)
                Text("Copy")
                    .font(.system(size: 17))
                Spacer(minLength: 0)
            }
            .foregroundStyle(theme.text)
            .padding(.horizontal, 16)
            .frame(height: isPopover ? 46 : 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(theme.surface, in: RoundedRectangle(cornerRadius: isPopover ? 14 : 16))
        .heldSheet(isPopover: isPopover, theme)
    }
}

/// A quiet word in a grey line that does something: the line's own grey, a little stronger
/// while pressed, and a finger's room around it.
struct QuietLinkStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .fontWeight(.medium)
            .opacity(!isEnabled ? 0.45 : configuration.isPressed ? 0.6 : 1)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
    }
}

/// Leave one of a group's bots asks for. A group takes only once or no, so those are the two,
/// and leave is given only for what can be read here.
private struct GroupApprovalCard: View {
    let approval: GroupApproval
    let name: String
    let look: AvatarLook?
    let isAnswering: Bool
    let answer: (Bool) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        Card(theme) {
            HStack(spacing: 7) {
                if let look { BotAvatar(look, size: 18) }
                Text(approval.command.isEmpty ? "\(name) asks leave" : "\(name) asks to run a command")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(theme.text)
            }
            if !approval.command.isEmpty {
                CardWell(text: approval.command, oneLine: false, theme: theme)
            }
            if !approval.description.isEmpty {
                // All of it can be read before leave is given: it scrolls where it is long.
                ScrollView {
                    Text(verbatim: ShownText.visible(approval.description, oneLine: false))
                        .font(.system(size: 14))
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
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if approval.offersDeny {
                    CardButton("Deny", theme: theme) { answer(false) }
                }
                if approval.canAllow {
                    CardButton("Allow once", isPrimary: true, theme: theme) { answer(true) }
                }
            }
            .padding(.top, 2)
            .disabled(isAnswering)
            .opacity(isAnswering ? 0.6 : 1)
        }
    }
}

/// The group's faces and name at the top of its chat: on a phone in a row over a small
/// pill with its name, as a bot's face is (`ChatHeader`). A tap shows its details, as a bot's
/// name pill does; an ask from the list's row menu (Rename Group) is taken here too.
struct GroupNamePill: View {
    let roster: RosterModel
    let group: GroupChat
    @Environment(DetailsAsk.self) private var asks
    @Environment(\.openBot) private var openBot
    @State private var showsDetails = false
    @State private var renameOnOpen = false
    /// A bot chosen in details, gone to once details have gone.
    @State private var goingTo: Bot.ID?
    @Environment(\.isWide) private var isWide
    @Environment(\.glassControls) private var isGlass
    @Environment(\.colorScheme) private var scheme

    static func key(_ id: String) -> String { "group:\(id)" }

    var body: some View {
        let theme = Theme(scheme)
        let title = ShownText.visible(group.name, oneLine: true)
        let looks = group.members.compactMap { roster.look(ofMember: $0.id, in: group) }
        Button { if isWide { asks.showPane(!asks.paneOpen) } else { showsDetails = true } } label: {
            if isWide {
                HStack(spacing: 8) {
                    // On glass the faces have no ring of their own, which would show as a patch.
                    GroupFaces(looks: looks, size: 26, ground: isGlass ? .clear : theme.raised)
                    Text(verbatim: title)
                        .font(.system(size: 17, weight: .medium))
                        .lineLimit(1)
                }
                .padding(.leading, 8)
                .padding(.trailing, 16)
                .frame(height: 44)
                .floating(in: Capsule(), theme: theme, glass: isGlass)
            } else {
                // On a phone, the group's faces in the middle over its name, as a bot's face is.
                FacedName(title: title, faceSize: ChatHeader.groupFace, overlap: ChatHeader.groupOverlap) {
                    if looks.isEmpty {
                        // None of its bots is on the gateway any more: a plain mark.
                        Image(systemName: "person.2")
                            .font(.system(size: 20))
                            .foregroundStyle(theme.secondaryText)
                    } else {
                        GroupFaces(looks: looks, size: ChatHeader.groupFace, ground: theme.canvas)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityHint("Shows details")
        .accessibilityShowsLargeContentViewer { Text(verbatim: title) }
        .navigationDestination(isPresented: $showsDetails) {
            GroupDetailsScreen(group: group, roster: roster, startsRenaming: renameOnOpen) { goingTo = $0 }
        }
        .onChange(of: asks.count, initial: true) {
            guard let rename = asks.take(for: Self.key(group.id)) else { return }
            if isWide { return asks.openPane(for: Self.key(group.id), rename: rename) }
            renameOnOpen = rename
            showsDetails = true
        }
        .onChange(of: showsDetails) {
            if showsDetails {
                asks.isShowing = true
            } else {
                renameOnOpen = false
                // Details have gone: the bot chosen there is opened over the group.
                if let id = goingTo {
                    goingTo = nil
                    openBot?(id)
                }
            }
        }
        .onAppear {
            // Back on screen with no details asked for: an ask that found no chat ends here.
            if !showsDetails, asks.botID == nil { asks.isShowing = false }
        }
    }
}
