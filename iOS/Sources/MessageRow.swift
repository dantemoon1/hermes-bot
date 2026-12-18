import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// What a row shows, read from the chat by the screen so the row reads nothing of it.
struct RowLook: Equatable {
    var team: [TeamActivity.Entry] = []
    /// The blocks its words are shown in. Nil for a date, a line about tools or a notice.
    var blocks: [StyledBlock]?
    var reactions: [Reaction] = []
    var canReact = false
    /// A reply that can change no more: stored, or arrived whole with nothing at work.
    var isSettled = true
    /// The person's words, for a message of theirs, without what the gateway added.
    var words: String?
    var reference: ChatRequest?
    var referenceTitle: String?
    /// Those words with each bot's handle drawn as the bot, where one names a bot.
    var drawnWords: AttributedString?
    /// What went with the person's stored message, and what is on its way with theirs.
    var parts = SentParts(stored: "")
    var onItsWay: [PickedFile] = []
    /// The bot another bot's message is from, or a message to another bot went to, as the
    /// roster has it now: a rename or a new face redraws the row.
    var sender: Sender?
}

struct Sender: Equatable {
    let bot: Bot
    let look: AvatarLook
}

/// One row of the chat. Compared by what it shows, so a word arriving elsewhere redraws
/// only the row it is in.
struct MessageRow: View, Equatable {
    let item: TranscriptItem
    let look: RowLook
    /// The colour of the bot being talked to, which the person's bubble takes.
    let color: AvatarColor
    let target: ChatTarget
    let roster: RosterModel
    /// A long press on a message: the sheet of its actions.
    let hold: (HeldMessage) -> Void
    /// A tap on the person's own reaction pill, which takes it off.
    let react: (String, Int) -> Void
    /// Goes to another bot's chat, from its name.
    let open: (Bot.ID) -> Void
    @Environment(\.colorScheme) private var scheme

    nonisolated static func == (one: MessageRow, other: MessageRow) -> Bool {
        one.item == other.item && one.look == other.look && one.color == other.color && one.target == other.target
    }

    private var speaker: String { target.isRegular ? "Hermes" : "the bot" }

    var body: some View {
        let theme = Theme(scheme)
        switch item {
        case .date(let date):
            Text(ChatDate.text(for: date))
                .font(.system(size: 13))
                .foregroundStyle(theme.secondaryText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        case .user(let id, let text):
            let words = look.words ?? text
            let parts = look.parts
            VStack(alignment: .trailing, spacing: 6) {
                // What was attached is shown as what it is, above the words.
                if !look.onItsWay.isEmpty || !parts.images.isEmpty || !parts.files.isEmpty {
                    SentAttachments(picked: look.onItsWay, images: parts.images, files: parts.files, target: target, roster: roster, color: color)
                        .holds { hold(HeldMessage(id: item.id, row: id, text: words, isPersons: true, at: $0)) }
                        .reactions(words.isEmpty ? look.reactions : [], isLeading: false, canChange: false, speaker: speaker) { _ in }
                }
                if let reference = look.reference, let title = look.referenceTitle {
                    RequestLabel(request: reference, title: title)
                }
                if !words.isEmpty {
                    // The person's bubble takes the colour of the bot they are talking to; the
                    // main bot's ink is black in light and white in dark.
                    Group {
                        if let drawn = look.drawnWords {
                            MentionText.text(drawn, size: 17, dark: scheme == .dark, bubble: color)
                        } else {
                            Text(verbatim: words)
                        }
                    }
                        .font(.system(size: 17))
                        .foregroundStyle(color.words(scheme))
                        .tint(color.words(scheme))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(color.fill(scheme), in: RoundedRectangle(cornerRadius: 20))
                        .holds { hold(HeldMessage(id: item.id, row: id, text: words, isPersons: true, at: $0)) }
                        // The bot's reactions to it; the person reacts to the bot's.
                        .reactions(look.reactions, isLeading: false, canChange: false, speaker: speaker) { _ in }
                        // Its words are its one block, scrolled to by a find in them rather
                        // than the row, whose pictures can be tall.
                        .id(ChatFind.partID(item.id, 0))
                }
            }
            .bubbleWidth(.trailing)
            .padding(.leading, 56)
        case .bot(let id, let text):
            Reply(blocks: look.blocks ?? [], theme: theme, target: target, roster: roster, isSettled: look.isSettled, item: item.id)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(theme.bubble, in: RoundedRectangle(cornerRadius: 20))
                .holds { hold(HeldMessage(id: item.id, row: id, text: text, isPersons: false, isReply: true, at: $0)) }
                .reactions(look.reactions, isLeading: true, canChange: look.canReact, speaker: speaker) { react($0, id) }
                .bubbleWidth()
                .padding(.trailing, 24)
        case .activity(_, let tools):
            let other = look.team.isEmpty ? tools : tools.filter { $0 != "message_agent" }
            VStack(alignment: .leading, spacing: 0) {
                if !other.isEmpty { CompletedWork(other.map { ShownText.visible($0, oneLine: true) }) }
                if !look.team.isEmpty {
                    TeamActivity(look.team) { id in open(id) }
                }
            }.padding(.horizontal, 4)
        case .notice(_, let notice):
            // Another bot's answer coming back leads to that bot's chat; a job of the bot's own
            // is said with the command it ran.
            let bot = look.sender?.bot
            Button { if let bot { open(bot.id) } } label: {
                HStack(spacing: 5) {
                    if let sender = look.sender { BotAvatar(sender.look, size: 15) }
                    // The command gives way first.
                    Text(verbatim: line(for: notice, to: bot)).lineLimit(1).layoutPriority(1)
                    if let command = notice.command {
                        Text(verbatim: "·")
                        Text(verbatim: ShownText.visible(command, oneLine: true))
                            .font(.system(size: 12, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(bot == nil)
            .font(.system(size: 13))
            .foregroundStyle(theme.secondaryText)
            .frame(maxWidth: .infinity)
        case .fromBot(let id, let message):
            // What another bot said to this one: on the bots' side, outlined and not filled.
            let sender = look.sender?.bot
            VStack(alignment: .leading, spacing: 5) {
                // A bot on this gateway: its name leads to its chat.
                Button { if let sender { open(sender.id) } } label: {
                    HStack(spacing: 5) {
                        if let face = look.sender?.look { BotAvatar(face, size: 16) }
                        Text(verbatim: "From \(ShownText.visible(sender?.title ?? message.name, oneLine: true))" + (message.wantsReply ? "" : " · No reply needed"))
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .disabled(sender == nil)
                .font(.system(size: 13))
                .foregroundStyle(theme.secondaryText)
                .padding(.horizontal, 4)
                Reply(blocks: look.blocks ?? [], theme: theme, target: target, roster: roster, isSettled: true, item: item.id)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(theme.hairline))
                    .contentShape(RoundedRectangle(cornerRadius: 20))
                    .holds { hold(HeldMessage(id: item.id, row: id, text: message.words, isPersons: false, at: $0)) }
                    .reactions(look.reactions, isLeading: true, canChange: false, speaker: speaker) { _ in }
            }
            .bubbleWidth()
            .padding(.trailing, 24)
        }
    }

    /// Hermes telling the bot its background work moved on: one quiet line.
    private func line(for notice: BackgroundNotice, to bot: Bot?) -> String {
        if let delivery = notice.delivery, let bot {
            let name = ShownText.visible(bot.title, oneLine: true)
            return switch delivery.outcome {
            case .answered: "\(name) answered"
            case .delivered: "Delivered to \(name)"
            case .unanswered: "\(name) didn't answer"
            case .unknown: "A message to \(name) ended"
            }
        }
        return notice.summary
    }
}

extension View {
    /// A long press on a message opens the sheet of its actions, as the reference's does.
    /// Alongside the chat's scrolling, not in its place: a swipe that starts on a bubble
    /// still scrolls (and moving the finger ends the press).
    func holds(_ action: @escaping (CGRect) -> Void) -> some View { modifier(Holds(action: action)) }
}

/// A long press, told where in the chat the bubble is: in the wide layout what it offers
/// comes up beside it.
private struct Holds: ViewModifier {
    let action: (CGRect) -> Void
    /// Not state: it changes with every step of a scroll, and nothing is drawn from it.
    private final class Place { var rect = CGRect.zero }
    @State private var place = Place()
    @Environment(\.isWide) private var isWide

    func body(content: Content) -> some View {
        content
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.35).onEnded { _ in action(place.rect) })
            .onGeometryChange(for: CGRect.self) { [isWide] in isWide ? $0.frame(in: .named(InlinePage.pane)) : .zero } action: { place.rect = $0 }
    }
}

/// What a bot said, block by block inside its one bubble.
struct Reply: View {
    @ScaledMetric(relativeTo: .body) private var bodySize = 17.0
    let blocks: [StyledBlock]
    let theme: Theme
    /// The chat it is in, which a file it names is read from. None in a group, whose files
    /// come beside its words.
    let target: ChatTarget?
    let roster: RosterModel
    /// The reply is finished: a file it names is fetched only then.
    var isSettled = true
    /// The message it is, so each block can be scrolled to by a find in it and a page it
    /// places is named by its row. None in a group, which has neither on the phone yet.
    var item: TranscriptItem.ID? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(ReplyRun.group(blocks, galleries: target != nil && isSettled)) { run in
                if run.blocks.count > 1, let target {
                    let paths = run.blocks.map(\.raw)
                    let picture: (String) -> AnyView = { path in
                        AnyView(HandedFile(path: path, target: target, roster: roster, tile: true).id(path))
                    }
                    if let format = run.first.presentation {
                        ReplyTableCard(format, table: run.first.raw, theme: theme, picture: { picture(paths[$0 + 1]) })
                            .measureReply(.card(format))
                            .id(run.first.raw)
                    } else {
                        ReplyGallery(paths: paths, picture: picture)
                            .measureReply(.gallery)
                    }
                } else {
                    self.block(run.first)
                        .id(item.map { ChatFind.partID($0, run.id) } ?? "#\(run.id)")
                }
            }
        }
        .font(.body)
        .foregroundStyle(theme.text)
        // Links, a bot's name among them, take the words' own colour.
        .tint(theme.text)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func block(_ block: StyledBlock) -> some View {
        switch block.kind {
        case .wallet(let kind):
            if isSettled, let itemID = item, let target, let chat = roster.openChat(for: target) {
                WalletButton(access: roster.walletAccess(for: target, chat: chat, prompt: itemID), kind: kind)
            } else {
                Text(block.text)
            }
        case .paragraph:
            MentionText.text(block.text, size: bodySize, dark: theme.isDark)
        case .heading(let level):
            MentionText.text(block.text, size: level <= 1 ? 22 : level == 2 ? 19 : 17, dark: theme.isDark)
                .font(.system(size: level <= 1 ? 22 : level == 2 ? 19 : 17, weight: .semibold))
                .padding(.top, 2)
        case .item(let marker, let depth):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: marker)
                    .foregroundStyle(theme.secondaryText)
                    .monospacedDigit()
                MentionText.text(block.text, size: bodySize, dark: theme.isDark)
            }
            .padding(.leading, CGFloat(depth) * 18)
        case .quote:
            Text(block.text)
                .foregroundStyle(theme.secondaryText)
                .padding(.leading, 12)
                .overlay(alignment: .leading) { Capsule().fill(theme.hairline).frame(width: 3) }
        case .code:
            ScrollView(.horizontal, showsIndicators: false) {
                Text(block.text)
                    .font(.system(size: 14, design: .monospaced))
                    .padding(10)
            }
            .background(theme.codeBlock, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.bubbleEdge))
        case .table:
            if isSettled, !block.showsSearchMatches, let format = block.presentation, format.isAction,
               let itemID = item, let target, let chat = roster.openChat(for: target),
               let action = chat.replyActions.state(itemID, block: block.id) {
                switch action {
                case .earlier, .updated:
                    Label(action == .earlier ? (format == .purchase ? "Earlier quote" : "Earlier " + format.preview.lowercased()) : "Updated above",
                          systemImage: format.actionSymbol)
                        .font(.footnote).foregroundStyle(theme.secondaryText)
                case .ready(let proposal), .requested(let proposal):
                    ActionCardBlock(
                        format: format,
                        proposal: proposal,
                        requested: action == .requested(proposal),
                        itemID: itemID,
                        blockID: block.id,
                        target: target,
                        chat: chat,
                        roster: roster,
                        theme: theme
                    )
                }
            } else if isSettled, !block.showsSearchMatches, let format = block.presentation,
               let card = ReplyTableCard(format, table: block.raw, theme: theme) {
                card.measureReply(.card(format)).id(block.raw)
            } else {
                HorizontalOverflowTable(cells: block.cells, theme: theme)
            }
        case .rule:
            Rectangle().fill(theme.hairline).frame(height: 1)
        case .file:
            // A view of its own for each file: what one fetched is never shown for
            // another whose name took its place.
            if let target {
                HandedFile(path: block.raw, target: target, roster: roster, isSettled: isSettled)
                    .id(block.raw)
            } else {
                Text(verbatim: block.raw)
            }
        case .page:
            // A group draws no page, as in Hermes's own app.
            if let target, let item {
                InlinePage(path: block.raw, target: target, roster: roster, chat: roster.chat(for: target), key: ChatModel.pageKey(item, block.id), isSettled: isSettled)
                    .id(block.raw)
            } else {
                Text(verbatim: block.raw)
            }
        }
    }
}

/// Raw Markdown table with visible horizontal scroll indicator and a subtle trailing fade
/// whenever columns extend past the visible width, so overflow never looks like clipped text.
private struct HorizontalOverflowTable: View {
    let cells: [[AttributedString]]
    let theme: Theme
    @State private var hasMoreRight = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                ForEach(Array(cells.enumerated()), id: \.offset) { row, columns in
                    GridRow {
                        ForEach(Array(columns.enumerated()), id: \.offset) { _, cell in
                            Text(cell).fontWeight(row == 0 ? .semibold : .regular)
                        }
                    }
                    if row < cells.count - 1 {
                        Rectangle().fill(theme.hairline).frame(height: 1)
                    }
                }
            }
            .padding(.bottom, 6)
        }
        .onScrollGeometryChange(for: Bool.self) { geo in
            geo.contentSize.width > geo.containerSize.width + 2
                && (geo.contentOffset.x + geo.contentInsets.leading + geo.containerSize.width) < geo.contentSize.width - 2
        } action: { _, more in
            if hasMoreRight != more { hasMoreRight = more }
        }
        .mask {
            if hasMoreRight {
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 28)
                }
            } else {
                Color.black
            }
        }
    }
}
