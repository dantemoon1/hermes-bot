import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// The field for finding words in the chat: a small pill floating over the chat's top
/// corner, as the bot's name floats over its middle.
struct FindBar: View {
    static let width: CGFloat = 280

    @Binding var query: String
    let count: Int
    /// Which of the finds is gone to, counting from the top. Nil with none.
    let place: Int?
    /// Asks to find, so ⌘F with the field open puts the caret back in it.
    let asks: Int
    /// A step through the finds: up the chat (-1) or down it (1).
    let step: (Int) -> Void
    let close: () -> Void
    @FocusState private var isFocused: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isCovered) private var isCovered

    var body: some View {
        let theme = Theme(scheme)
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.secondaryText)
            TextField("Find in Chat", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(theme.text)
                .focused($isFocused)
                // Return goes up the chat, to older finds, as the chat is read from its end;
                // Shift-Return comes back down.
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers == .shift { step(1) } else if press.modifiers.isEmpty { step(-1) } else { return .ignored }
                    return .handled
                }
                .onExitCommand(perform: close)
                .accessibilityLabel("Find in chat")
            if ChatFind.needle(query) != nil {
                // Only what is on screen is looked through, and that is what is counted.
                Text(count == 0 ? "None" : "\((place ?? 0) + 1) of \(count)")
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(theme.secondaryText)
                    .fixedSize()
                    .help("Looks through the messages on screen")
                button("chevron.up", "Previous", theme) { step(-1) }
                    .disabled(count == 0)
                button("chevron.down", "Next", theme) { step(1) }
                    .disabled(count == 0)
            }
            button("xmark", "Close", theme, action: close)
        }
        .padding(.leading, 12)
        .padding(.trailing, 5)
        .frame(width: Self.width, height: 38)
        .background(theme.control, in: Capsule())
        .overlay(Capsule().strokeBorder(theme.hairline))
        .shadow(color: theme.floatShadow, radius: 6, y: 2)
        // Under a panel it takes no keys, as the composer takes none.
        .disabled(isCovered)
        .onAppear { isFocused = true }
        .onChange(of: asks) { isFocused = true }
    }

    private func button(_ symbol: String, _ label: String, _ theme: Theme, action: @escaping () -> Void) -> some View {
        WhenHovered { isHovered in
            Button(action: action) {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isHovered ? theme.text : theme.secondaryText)
                    .frame(width: 26, height: 26)
                    .background(theme.hover.opacity(isHovered ? 1 : 0), in: Circle())
                    .contentShape(Circle())
            }
        }
        .buttonStyle(.plain)
        // The caret stays in the field.
        .focusable(false)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// How large the chat's words are shown: ⌘+, ⌘− and ⌘0. Kept on this Mac only.
enum TextZoom {
    static let key = "chatTextZoom"
    static let steps: [Double] = [0.85, 1, 1.15, 1.3, 1.5, 1.75]

    /// One of the steps, whatever was kept.
    static func clamped(_ zoom: Double) -> CGFloat {
        CGFloat(steps.min { abs($0 - zoom) < abs($1 - zoom) } ?? 1)
    }

    /// The next step larger (1) or smaller (-1), staying at the ends.
    static func step(_ by: Int, from zoom: Double) -> Double {
        let at = steps.firstIndex(of: Double(clamped(zoom))) ?? 1
        return steps[min(max(at + by, 0), steps.count - 1)]
    }
}
