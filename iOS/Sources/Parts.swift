import HermesBotUI
import SwiftUI
import UIKit

/// A round control floating over the content, as the reference's Search, New and Back.
struct RoundButton: View {
    let symbol: String
    let label: String
    var size: CGFloat = 44
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.glassControls) private var isGlass
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let theme = Theme(scheme)
        Button(action: action) {
            Image(systemName: symbol)
                .contentTransition(.symbolEffect(.replace))
                .centred(symbol: symbol, size: size * 0.4)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: symbol)
                .font(.system(size: size * 0.4, weight: .medium))
                .frame(width: size, height: size)
                .floating(in: Circle(), theme: theme, glass: isGlass, interactive: isEnabled)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

extension EnvironmentValues {
    /// The round buttons and pills here are drawn as Liquid Glass: set by every bar of glass
    /// (a chat's `ChatBar`, as the reference has them, the lists' bar, details' bars and the
    /// wide sidebar's top).
    @Entry var glassControls = false
}

extension View {
    /// A bar's whole span, out to the screen's edge, takes touches, as a system bar's does,
    /// so a tap between its controls never reaches what scrolls under it.
    func barBackdrop(_ edges: Edge.Set) -> some View {
        background(Color.clear.contentShape(Rectangle()).ignoresSafeArea(edges: edges))
    }

    /// A control floating over the content: raised, with a hairline and a soft shadow, or
    /// Liquid Glass, which brings its own edge and depth and keeps what is on it readable
    /// over whatever scrolls under it. `interactive` glass answers a touch, as a button's
    /// does; a box to type in is still.
    @ViewBuilder
    func floating(in shape: some InsettableShape, theme: Theme, glass: Bool, interactive: Bool = true) -> some View {
        if glass {
            foregroundStyle(.primary)
                .contentShape(shape)
                .glassEffect(.regular.interactive(interactive), in: shape)
        } else {
            foregroundStyle(theme.text)
                .background(theme.raised, in: shape)
                .overlay(shape.strokeBorder(theme.hairline.opacity(theme.isDark ? 1 : 0.6)))
                .shadow(color: theme.floatShadow, radius: 10, y: 3)
                .contentShape(shape)
        }
    }
}

/// The one filled button on a screen.
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        let theme = Theme(scheme)
        configuration.label
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(isEnabled ? theme.canvas : theme.secondaryText)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(isEnabled ? theme.text : theme.surface, in: Capsule())
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

/// When a chat last moved, as a roster row says it: the time today, the day this week,
/// the date before that.
enum RowTime {
    static func text(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        if let week = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now)), date >= week {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(date: .numeric, time: .omitted)
    }
}

extension Image {
    /// A menu's symbol in red, beside a destructive item's red words: the app's tint would
    /// otherwise draw it in the colour of the text.
    static func destructive(_ symbol: String) -> Image {
        guard let image = UIImage(systemName: symbol) else { return Image(systemName: symbol) }
        return Image(uiImage: image.withTintColor(.systemRed, renderingMode: .alwaysOriginal))
    }
}

/// A field for something secret, masked. Where it may be looked at (a key pasted for the
/// bot, never a password) an eye shows it, and it hides again once the field is left.
struct SecretField: View {
    let placeholder: String
    @Binding var value: String
    let canReveal: Bool
    let theme: Theme
    @State private var isRevealed = false
    /// The field showing the key has had the keyboard: leaving it then hides the key. The
    /// swap from the masked field may drop the keyboard on the way, which is not leaving.
    @State private var focusedShown = false
    @FocusState private var isFocused: Bool
    @Environment(\.scenePhase) private var phase

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if isRevealed {
                    TextField(placeholder, text: $value)
                        .font(.system(size: 15, design: .monospaced))
                } else {
                    SecureField(placeholder, text: $value)
                        .font(.system(size: 16))
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .textContentType(nil)
            .focused($isFocused)
            if canReveal {
                Button {
                    focusedShown = false
                    isRevealed.toggle()
                    // The keyboard goes to the field swapped in, once it is there, so that
                    // leaving it hides the key again.
                    Task {
                        try? await Task.sleep(for: .milliseconds(50))
                        isFocused = true
                        // A field that kept the keyboard through the swap says nothing of it.
                        try? await Task.sleep(for: .milliseconds(300))
                        if isFocused, isRevealed { focusedShown = true }
                    }
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                        .font(.system(size: 15))
                        .foregroundStyle(theme.secondaryText)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isRevealed ? "Hide" : "Show")
            }
        }
        .onChange(of: isFocused) { _, now in
            if now, isRevealed { focusedShown = true }
            if !now, focusedShown { isRevealed = false; focusedShown = false }
        }
        // Never left showing for the app switcher's picture.
        .onChange(of: phase) { _, now in if now != .active { isRevealed = false; focusedShown = false } }
    }
}
