import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// Finding words in the chat, docked above the keyboard in the message box's place, as
/// Safari's Find on Page: the field with how many it found, up and down, and Done. Only what
/// is on screen is looked through, as on the Mac.
struct FindBar: View {
    @Binding var query: String
    let count: Int
    /// Which of the finds is gone to, counting from the top. Nil with none.
    let place: Int?
    /// A step through the finds: up the chat (-1) or down it (1).
    let step: (Int) -> Void
    let close: () -> Void
    @Environment(\.isCovered) private var isCovered
    @FocusState private var isFocused: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        let isLooking = ChatFind.needle(query) != nil
        // Liquid Glass, as the message box whose place it takes: the field, up and down
        // together, and Done, drawn as one set.
        GlassEffectContainer {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                TextField("Find in Chat", text: $query)
                    .font(.system(size: 17))
                    .foregroundStyle(.primary)
                    .focused($isFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    // Return goes up the chat, to older finds, as the chat is read from its
                    // end; the keyboard stays.
                    .onSubmit {
                        step(-1)
                        isFocused = true
                    }
                    // Shift-Return back down, with a hardware keyboard, as on the Mac.
                    .onKeyPress(keys: [.return]) { press in
                        // Caps Lock counts as one held too.
                        guard press.modifiers.contains(.shift), press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
                        step(1)
                        return .handled
                    }
                    .accessibilityLabel("Find in chat")
                    .accessibilityHint("Looks through the messages on screen")
                if isLooking {
                    Text(count == 0 ? "None" : "\((place ?? 0) + 1) of \(count)")
                        .font(.system(size: 13))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                if !query.isEmpty {
                    Button {
                        query = ""
                        isFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear")
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 44)
            // The words are typed on it, so it does not answer a touch as a button does.
            .floating(in: Capsule(), theme: theme, glass: true, interactive: false)
            HStack(spacing: 0) {
                button("chevron.up", "Previous", theme) { step(-1) }
                button("chevron.down", "Next", theme) { step(1) }
            }
            .opacity(count == 0 ? 0.35 : 1)
            .floating(in: Capsule(), theme: theme, glass: true, interactive: count > 0)
            .disabled(count == 0)
            Button(action: close) {
                Text("Done")
                    .font(.system(size: 17, weight: .medium))
                    .padding(.horizontal, 14)
                    .frame(minWidth: 44, minHeight: 44)
                    .floating(in: Capsule(), theme: theme, glass: true)
            }
            .buttonStyle(.plain)
            // Escape is search's while its palette is over the chat.
            .keyboardShortcut(isCovered ? nil : .cancelAction)
        }
        }
        .chatColumn()
        .padding(.top, 6)
        .padding(.bottom, 8)
        .onAppear { isFocused = true }
    }

    private func button(_ symbol: String, _ label: String, _ theme: Theme, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

extension ChatFind {
    /// Where to scroll for a part of a message: one of its blocks.
    static func partID(_ item: TranscriptItem.ID, _ block: Int) -> String { "\(item)#\(block)" }
}
