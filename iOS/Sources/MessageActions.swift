import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI
import UIKit

/// The message a long press was made on: what the sheet of its actions is for.
struct HeldMessage: Identifiable, Equatable {
    let id: TranscriptItem.ID
    /// The stored row, for a reaction, Retry or Undo. Below nothing for one still on its way.
    let row: Int
    /// The whole message as written, for Copy.
    let text: String
    let isPersons: Bool
    /// This bot's own reply, which alone takes the person's reactions and Retry: not what
    /// another bot said to it.
    var isReply = false
    /// Where it is in the chat, in the wide layout.
    var at: CGRect = .zero
}

/// What the sheet offers for a message as the chat now is.
struct HeldOffers {
    let canReact: Bool
    let hasTurn: Bool
    let canCopy: Bool

    @MainActor
    init(_ held: HeldMessage, in chat: ChatModel) {
        canReact = held.isReply && chat.canReact(held.row)
        hasTurn = held.isPersons ? chat.canUndo(held.row) : held.isReply && chat.canRetry(held.row)
        // A message of pictures and files alone has no words to copy.
        canCopy = !held.text.isEmpty
    }

    var isEmpty: Bool { !canReact && !hasTurn && !canCopy }

    /// How tall the sheet is for what it offers, so it sits snug on its rows: its padding,
    /// the reactions' row, each group of a row, and the gaps between them.
    var height: CGFloat {
        let rows: [CGFloat] = (canReact ? [48] : []) + (hasTurn ? [54] : []) + (canCopy ? [54] : [])
        return 36 + rows.reduce(0, +) + CGFloat(max(rows.count - 1, 0)) * 12
    }
}

/// What a long press on a message offers, as the reference's sheet does (`005`): the six
/// reactions along its top for a bot's reply, then Retry or Undo on the latest turn, then
/// Copy. Read from the chat as it is now, so a turn that moved on while the sheet is up
/// takes its action away.
struct MessageActionsSheet: View {
    let held: HeldMessage
    let target: ChatTarget
    let chat: ChatModel
    let roster: RosterModel
    /// Beside the message and not at the foot of the screen: smaller.
    var isPopover = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let theme = Theme(scheme)
        let offers = HeldOffers(held, in: chat)
        let mine = chat.myReaction(on: held.row)
        VStack(spacing: isPopover ? 10 : 12) {
            if offers.canReact {
                HStack(spacing: 0) {
                    ForEach(ChatModel.quickReactions, id: \.self) { emoji in
                        Button {
                            dismiss()
                            chat.react(emoji, to: held.row, of: target, through: roster)
                        } label: {
                            Text(emoji)
                                .font(.system(size: isPopover ? 20 : 24))
                                .frame(width: isPopover ? 38 : 48, height: isPopover ? 38 : 48)
                                .background(emoji == mine ? theme.chosen : theme.surface, in: Circle())
                                .overlay(Circle().strokeBorder(emoji == mine ? theme.text.opacity(0.16) : .clear))
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel(emoji == mine ? "\(emoji), your reaction" : emoji)
                    }
                }
            }
            if offers.hasTurn {
                group(theme) {
                    if held.isPersons {
                        row("arrow.uturn.backward", "Undo", theme) { chat.undo(target, through: roster) }
                    } else {
                        row("arrow.clockwise", "Retry", theme) { chat.retry(target, through: roster) }
                    }
                }
            }
            if offers.canCopy {
                group(theme) {
                    row("doc.on.doc", "Copy", theme) { UIPasteboard.general.string = held.isReply ? ReplyFormat.copyText(held.text) : held.text }
                }
            }
        }
        .heldSheet(isPopover: isPopover, theme)
    }

    private func group(_ theme: Theme, @ViewBuilder rows: () -> some View) -> some View {
        VStack(spacing: 0) { rows() }
            .background(theme.surface, in: RoundedRectangle(cornerRadius: isPopover ? 14 : 16))
    }

    private func row(_ symbol: String, _ title: String, _ theme: Theme, action: @escaping () -> Void) -> some View {
        Button {
            dismiss()
            action()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 17))
                    .frame(width: 24)
                Text(title)
                    .font(.system(size: 17))
                Spacer(minLength: 0)
            }
            .foregroundStyle(theme.text)
            .padding(.horizontal, 16)
            .frame(height: isPopover ? 46 : 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

extension View {
    /// What a long press on a message offers: in a sheet at a phone's foot, and beside the
    /// message in the wide layout, where `at` says it is, by the part of it between the bar
    /// over the chat and the message box.
    func heldActions<Held: Identifiable>(
        _ held: Binding<Held?>, at: KeyPath<Held, CGRect>, between: (top: CGFloat?, bottom: CGFloat?),
        height: @escaping (Held) -> CGFloat, @ViewBuilder actions: @escaping (Held) -> some View
    ) -> some View {
        modifier(HeldActions(held: held, at: at, between: between, height: height, actions: actions))
    }

    /// The room around what a long press offers.
    func heldSheet(isPopover: Bool, _ theme: Theme) -> some View {
        padding(.horizontal, isPopover ? 12 : 16)
            .padding(.top, isPopover ? 12 : 28)
            .padding(.bottom, isPopover ? 12 : 8)
            .frame(width: isPopover ? 280 : nil)
            .frame(maxHeight: isPopover ? nil : .infinity, alignment: .top)
            .background(theme.canvas.ignoresSafeArea())
    }

    /// Reactions as small pills on the bubble's bottom edge, at its leading corner for a bot's
    /// reply and its trailing one for the person's message. One emoji from both sides is one
    /// pill with a count. The person's own is lit, and a tap on it takes it off.
    @ViewBuilder
    func reactions(_ reactions: [Reaction], isLeading: Bool, canChange: Bool, speaker: String, change: @escaping (String) -> Void) -> some View {
        if reactions.isEmpty {
            self
        } else {
            self
                .overlay(alignment: isLeading ? .bottomLeading : .bottomTrailing) {
                    ReactionPills(reactions: reactions, canChange: canChange, speaker: speaker, change: change)
                        .padding(.horizontal, 10)
                        .offset(y: 22)
                }
                .padding(.bottom, 20)
        }
    }
}

private struct HeldActions<Held: Identifiable, Actions: View>: ViewModifier {
    @Binding var held: Held?
    let at: KeyPath<Held, CGRect>
    let between: (top: CGFloat?, bottom: CGFloat?)
    let height: (Held) -> CGFloat
    @ViewBuilder let actions: (Held) -> Actions
    @Environment(\.isWide) private var isWide
    @Environment(\.colorScheme) private var scheme

    private var place: CGRect {
        guard var rect = held?[keyPath: at] else { return .zero }
        let (top, bottom) = (max(rect.minY, between.top ?? 0), min(rect.maxY, between.bottom ?? rect.maxY))
        (rect.origin.y, rect.size.height) = (top, max(1, bottom - top))
        return rect
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: isWide ? .constant(nil) : $held) { held in
                actions(held)
                    .presentationDetents([.height(height(held))])
                    .presentationDragIndicator(.visible)
                    .presentationCornerRadius(32)
            }
            .popover(item: isWide ? $held : .constant(nil), attachmentAnchor: .rect(.rect(place))) { held in
                actions(held)
                    .presentationBackground(Theme(scheme).canvas)
            }
            .onChange(of: isWide) { held = nil }
    }
}

private struct ReactionPills: View {
    let reactions: [Reaction]
    let canChange: Bool
    let speaker: String
    let change: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    /// One emoji's pill. The person's own is lit: a step darker than the bot's, with a firmer edge.
    private func pill(_ emoji: String, count: Int, isMine: Bool, _ theme: Theme) -> some View {
        HStack(spacing: 4) {
            Text(emoji).font(.system(size: 15))
            if count > 1 {
                Text("\(count)").font(.system(size: 13)).monospacedDigit().foregroundStyle(theme.secondaryText)
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(isMine ? theme.chosen : theme.control, in: Capsule())
        .overlay(Capsule().strokeBorder(isMine ? theme.text.opacity(0.16) : theme.hairline))
        // A ring of the page's own colour, so the pill sits clear of the bubble's edge.
        .background(Capsule().stroke(theme.canvas, lineWidth: 3))
    }

    var body: some View {
        let theme = Theme(scheme)
        let capSpeaker = speaker == "Hermes" ? "Hermes" : "The bot"
        // In the order first given, one pill to each emoji.
        let emoji = reactions.map(\.emoji).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        HStack(spacing: 4) {
            ForEach(emoji, id: \.self) { one in
                let from = reactions.filter { $0.emoji == one }
                let isMine = from.contains(where: \.isPersons)
                let who = isMine ? (from.count > 1 ? "You and \(speaker)" : "You") : capSpeaker
                if isMine, canChange {
                    Button { change(one) } label: { pill(one, count: from.count, isMine: true, theme) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(one), \(who). Remove your reaction")
                } else {
                    pill(one, count: from.count, isMine: isMine, theme)
                        .accessibilityLabel("\(one), \(who)")
                }
            }
        }
    }
}
