import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// The menu above the message box while a slash command is being typed, in the look of the
/// reference's @-mention menu (`043`): a floating card of rows, grouped. A tap chooses.
struct SlashMenu: View {
    let commands: [SlashCommand]
    var isRegular = false
    let choose: (SlashCommand) -> Void
    @Environment(\.colorScheme) private var scheme

    private static let rowHeight: CGFloat = 54
    private static let headingHeight: CGFloat = 30

    var body: some View {
        let theme = Theme(scheme)
        let groups = SlashCommand.Group.allCases.compactMap { group -> (SlashCommand.Group, [SlashCommand])? in
            let rows = commands.filter { $0.group == group }
            return rows.isEmpty ? nil : (group, rows)
        }
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(groups, id: \.0) { group, rows in
                    Text(group.rawValue)
                        .font(.system(size: 13))
                        .foregroundStyle(theme.secondaryText)
                        .padding(.leading, 12)
                        .padding(.bottom, 4)
                        .frame(height: Self.headingHeight, alignment: .bottomLeading)
                    ForEach(rows) { row($0, theme) }
                }
            }
            .padding(6)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: Self.height(for: commands))
        .background(theme.raised, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(theme.hairline))
        .shadow(color: theme.floatShadow, radius: 12, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Commands")
    }

    /// As tall as its rows, up to a height that leaves the chat in sight; then it scrolls,
    /// cut through the middle of a row so that it plainly goes on.
    static func height(for commands: [SlashCommand]) -> CGFloat {
        let groups = Set(commands.map(\.group)).count
        return min(CGFloat(commands.count) * rowHeight + CGFloat(groups) * headingHeight + 12, 300)
    }

    private func row(_ command: SlashCommand, _ theme: Theme) -> some View {
        let summary = command.about(isRegular: isRegular)
        return Button { choose(command) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: "/\(command.name)")
                        .font(.system(size: 15, design: .monospaced))
                        .foregroundStyle(theme.text)
                    if !command.hint.isEmpty {
                        Text(command.hint)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(theme.secondaryText)
                            .lineLimit(1)
                    }
                }
                Text(summary)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: Self.rowHeight, maxHeight: Self.rowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("/\(command.name), \(summary)")
    }
}

/// The other bots to name, while a handle is typed at the end of the box: a floating card of
/// faces and names, as the reference's (`043`). A tap puts the handle in.
struct MentionMenu: View {
    let bots: [Bot]
    let roster: RosterModel
    let choose: (Bot) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(spacing: 0) {
            ForEach(Array(bots.enumerated()), id: \.element.id) { index, bot in
                Button { choose(bot) } label: {
                    HStack(spacing: 12) {
                        BotAvatar(roster.look(for: bot), size: 26)
                        Text(verbatim: ShownText.visible(bot.title, oneLine: true))
                            .font(.system(size: 17))
                            .foregroundStyle(theme.text)
                        Text(verbatim: "@\(roster.handle(of: bot))")
                            .font(.system(size: 15))
                            .foregroundStyle(theme.secondaryText)
                        Spacer(minLength: 0)
                    }
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .frame(height: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(bot.title), @\(roster.handle(of: bot))")
                if index < bots.count - 1 {
                    theme.hairline.frame(height: 1).padding(.leading, 52)
                }
            }
        }
        .padding(.vertical, 4)
        .background(theme.raised, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(theme.hairline))
        .shadow(color: theme.floatShadow, radius: 12, y: 4)
    }
}

/// What a slash command left in the chat: a centred grey line for a change, a quiet card
/// for something to read, and a card with a dashed edge for an answer on the side, so it
/// is never taken for part of the chat. In this run of the app only.
struct NoteView: View {
    let note: ChatNote
    let bot: String
    let dismiss: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        switch note.kind {
        case .line:
            Text(note.text ?? "\(note.asked)…")
                .font(.system(size: 13))
                .foregroundStyle(theme.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
        case .readout:
            card(theme, dashed: false, title: note.asked, subtitle: bot) {
                // Hermes lines its readouts up with spaces: unwrapped, and scrolled sideways.
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(note.text ?? "")
                        .font(.system(size: 13, design: .monospaced))
                        .lineSpacing(3)
                        .foregroundStyle(theme.text)
                        .textSelection(.enabled)
                        .fixedSize()
                }
            }
        case .aside(let question):
            card(theme, dashed: true, title: "/btw", subtitle: "Side answer") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(question)
                        .font(.system(size: 15))
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    theme.hairline.frame(height: 1)
                    Text(note.text.map(Self.inline) ?? AttributedString("Thinking…"))
                        .font(.system(size: 17))
                        .foregroundStyle(note.text == nil ? theme.secondaryText : theme.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Not part of the chat")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.secondaryText)
                }
            }
        }
    }

    private func card(_ theme: Theme, dashed: Bool, title: String, subtitle: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 0) {
                Text(verbatim: title.split(separator: " ").first.map(String.init) ?? title)
                    .font(.system(size: 14, design: .monospaced))
                    .foregroundStyle(theme.text)
                Text(verbatim: " · \(subtitle)")
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
            content()
                .padding(.trailing, 8)
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(dashed ? Color.clear : theme.codeBlock, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(dashed ? theme.secondaryText.opacity(0.45) : theme.hairline, style: StrokeStyle(lineWidth: 1, dash: dashed ? [4, 3] : []))
        )
    }

    private static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
