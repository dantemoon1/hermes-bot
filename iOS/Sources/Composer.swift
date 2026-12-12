import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Where a message is typed, at the foot of the chat: a round plus for what to attach
/// beside the box, and what is attached above the words.
struct Composer: View {
    let target: ChatTarget
    @Bindable var chat: ChatModel
    let roster: RosterModel
    /// Where the top of a menu over the chat is, in the chat's pane, or nil with none open:
    /// a page's line under one is not in sight.
    var menuTop: (CGFloat?) -> Void = { _ in }
    @FocusState private var typing: Bool
    /// Shift-Return is adding a line.
    @State private var asksForLine = false
    @Environment(\.isCovered) private var isCovered
    @Environment(\.colorScheme) private var scheme

    /// The set of clarifying questions the box answers while it is open, and while its
    /// answer is on its way (the box then takes nothing).
    private var clarifying: ChatQuestions.Asked? { chat.questions.clarifying }
    private var clarifyAnswering: Bool { clarifying.map { $0.state != .open } ?? false }

    /// The commands the slash menu shows for what is typed, or nil when it is not open. Not
    /// while the box answers the bot's questions, nor while a command waits to be agreed to.
    private var menu: [SlashCommand]? {
        guard clarifying == nil, chat.confirming == nil else { return nil }
        return SlashCommand.matching(chat.draft, offered: ChatModel.offeredCommands(for: target, roster: roster), includeRegularExtras: target.isRegular)
    }

    /// The other bots that answer to a handle being typed at the end of the box, in a bot's
    /// chat: a bot can be asked to write to another by name.
    private var mentions: [Bot] {
        guard clarifying == nil, chat.confirming == nil, menu == nil, let typed = GroupMention.typing(in: chat.draft) else { return [] }
        // No more than fit above the box: typing narrows them.
        return Array(roster.mentionChoices(for: typed, in: target).prefix(7))
    }

    /// A command that wants words after it is put in the box to type them; any other runs.
    private func choose(_ command: SlashCommand) {
        if command.waitsForWords {
            chat.draft = "/\(command.name) "
        } else {
            chat.draft = "/\(command.name)"
            chat.submit(to: target, through: roster)
        }
        typing = true
    }

    private func chooseMention(_ bot: Bot) {
        chat.draft = GroupMention.finish(chat.draft, with: roster.handle(of: bot))
        typing = true
    }

    private var hasWords: Bool { !chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The plus is beside the box: not where the gateway takes no files, nor for an answer.
    private var showsPlus: Bool { !chat.cannotAttach && clarifying == nil }

    private var canSend: Bool {
        // Not while files are still being read, nor while approvals are being changed.
        guard chat.filesBeingRead == 0, !chat.approvalsHeld else { return false }
        // Words can join an answer under way; what is attached needs a message of its own.
        return chat.isWorking ? chat.canAddToTurn && hasWords : chat.commandOpen == nil && (hasWords || !chat.attachments.isEmpty)
    }

    var body: some View {
        let theme = Theme(scheme)
        GlassEffectContainer(spacing: 8) {
        HStack(alignment: .bottom, spacing: 8) {
            if showsPlus {
                AttachPlus(
                    canAttach: chat.canAttach, expect: { chat.expect($0) },
                    attach: { chat.attach($0, expected: $1, lost: $2) }, attachPicture: { chat.attach(picture: $0) })
            }
            VStack(alignment: .leading, spacing: 0) {
                if !chat.attachments.isEmpty || chat.attachProblem != nil {
                    attached(theme)
                }
                HStack(alignment: .bottom, spacing: 8) {
                    TextField(clarifying != nil ? "Type your own answer" : "Ask \(target.speakerTitle)", text: $chat.draft, axis: .vertical)
                        .lineLimit(1...6)
                        .font(.system(size: 17))
                        .foregroundStyle(.primary)
                        .focused($typing)
                        .returnSends(typing: $typing, asksForLine: $asksForLine) { if menu == nil, let bot = mentions.first { chooseMention(bot) } else { send() } }
                        .disabled(clarifyAnswering)
                        .padding(.leading, 18)
                        .padding(.vertical, 12)
                    button(theme)
                }
            }
            .frame(minHeight: 48)
            // Liquid Glass, with the plus beside it, as Messages has them; what is typed stays
            // readable over whatever scrolls under it. Still to a touch: it is typed in.
            .floating(in: RoundedRectangle(cornerRadius: 24, style: .continuous), theme: theme, glass: true, interactive: false)
        }
        }
        // The slash menu and the bots to name float above the box, over the chat.
        .overlay(alignment: .top) {
            // A view even with no menu, so its going is measured too.
            VStack(alignment: .leading, spacing: 0) {
                if let menu {
                    SlashMenu(commands: menu, isRegular: target.isRegular, choose: choose)
                        .padding(.leading, showsPlus ? 56 : 0)
                } else if !mentions.isEmpty {
                    MentionMenu(bots: mentions, roster: roster, choose: chooseMention)
                        .padding(.leading, showsPlus ? 56 : 0)
                }
            }
            .onGeometryChange(for: CGFloat?.self) { $0.size.height > 0 ? $0.frame(in: .named(InlinePage.pane)).minY : nil } action: { menuTop($0) }
            .alignmentGuide(.top) { $0[.bottom] + 8 }
        }
        .chatColumn()
        .padding(.top, 6)
        .padding(.bottom, 8)
        // Return in this box is a new line, which would close a menu and choose nothing:
        // with a menu open it chooses the first row, as Send does, and adds no line. Not
        // Shift-Return.
        .onChange(of: chat.draft) { old, new in
            defer { asksForLine = false }
            guard new == old + "\n", !asksForLine, clarifying == nil, chat.confirming == nil else { return }
            if let first = SlashCommand.matching(old, offered: ChatModel.offeredCommands(for: target, roster: roster), includeRegularExtras: target.isRegular)?.first {
                chat.draft = old
                choose(first)
            } else if let typed = GroupMention.typing(in: old), let bot = roster.mentionChoices(for: typed, in: target).first {
                chat.draft = old
                chooseMention(bot)
            }
        }
        // Not from under search, which would be typed here instead.
        .onChange(of: chat.focusAsks) { if !isCovered { typing = true } }
        .task { await roster.readCommands() }
    }

    /// What the arrow does, and Return on a hardware keyboard beside it: answers the question
    /// showing, or chooses in an open menu, or sends.
    private func send() {
        if clarifying != nil {
            if !clarifyAnswering, chat.questions.canAnswerShowing(with: chat.draft), chat.questions.answerShowing(with: chat.draft, for: target) { chat.draft = "" }
        } else if let first = menu?.first {
            choose(first)
        } else if canSend {
            chat.submit(to: target, through: roster)
        }
    }

    /// With words typed the button sends them, even mid-answer; with none while the bot
    /// works, it stops it.
    @ViewBuilder
    private func button(_ theme: Theme) -> some View {
        if clarifyAnswering {
            if chat.canStop { round("stop.fill", "Stop", theme) { chat.stop(target) } }
        } else if clarifying != nil {
            if chat.questions.canAnswerShowing(with: chat.draft) {
                round("arrow.up", "Answer", theme, action: send)
            }
        } else if canSend {
            // With the slash menu open it chooses, as a tap on its first row would.
            round("arrow.up", "Send", theme, action: send)
        } else if hasWords || !chat.attachments.isEmpty {
            // Something to send that cannot go yet: seen, and does nothing.
            round("arrow.up", "Send", theme) {}
                .opacity(0.35)
                .disabled(true)
        } else if chat.canStop {
            round("stop.fill", "Stop", theme) { chat.stop(target) }
        }
    }

    private func round(_ symbol: String, _ label: String, _ theme: Theme, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: symbol == "stop.fill" ? 12 : 15, weight: .semibold))
                .foregroundStyle(theme.canvas)
                .frame(width: 34, height: 34)
                .background(theme.text, in: Circle())
        }
        .buttonStyle(.plain)
        .padding(.trailing, 7)
        .padding(.bottom, 7)
        .accessibilityLabel(label)
    }

    // MARK: Attaching

    /// What is attached, above the words, and why something could not be.
    private func attached(_ theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !chat.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(chat.attachments) { file in
                            PickedChip(file: file) { chat.removeAttachment(file.id) }
                        }
                    }
                    .padding(.top, 6)
                    .padding(.trailing, 6)
                }
            }
            if let problem = chat.attachProblem {
                Text(problem)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 8)
        .padding(.horizontal, 10)
    }
}
