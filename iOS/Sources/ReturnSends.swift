import SwiftUI
import UIKit

extension View {
    /// In the wide layout Return on a hardware keyboard sends and Shift-Return is a new line,
    /// as on the Mac. The keyboard on the screen, and a phone's hardware one, keep Return a
    /// new line. `asksForLine` is set as Shift-Return is about to add its line, which the box
    /// then does not take for a Return that chooses from a menu.
    func returnSends(typing: FocusState<Bool>.Binding, asksForLine: Binding<Bool>, _ send: @escaping () -> Void) -> some View {
        modifier(ReturnSends(typing: typing, asksForLine: asksForLine, send: send))
    }
}

private struct ReturnSends: ViewModifier {
    let typing: FocusState<Bool>.Binding
    @Binding var asksForLine: Bool
    let send: () -> Void
    @Environment(\.isWide) private var isWide

    func body(content: Content) -> some View {
        // Never heard from the keyboard on the screen.
        content.onKeyPress(keys: [.return], phases: [.down, .repeat]) { press in
            guard isWide, !press.modifiers.contains(.command), !press.modifiers.contains(.control),
                  let field = UIResponder.textField, field.markedTextRange == nil
            else { return .ignored }
            if !press.modifiers.isDisjoint(with: [.shift, .option]) {
                asksForLine = true
                field.insertText("\n")
            } else if press.phase == .down {
                send()
            }
            return .handled
        }
        // The field stops being typed in as the key is let go, whatever was made of the press.
        .onSubmit {
            guard isWide else { return }
            DispatchQueue.main.async { if !Wide.isPresentedOver { typing.wrappedValue = true } }
        }
    }
}

extension UIResponder {
    private static weak var first: UIResponder?

    @objc fileprivate func noteAsFirst(_ sender: Any?) { Self.first = self }

    /// What is being typed in.
    static var beingTypedIn: UIResponder? {
        first = nil
        UIApplication.shared.sendAction(#selector(noteAsFirst), to: nil, from: nil, for: nil)
        return first is UITextInput ? first : nil
    }

    /// What is being typed in. One with marked text holds words not yet settled (Japanese,
    /// say), and Return settles them.
    static var textField: UITextInput? { beingTypedIn as? UITextInput }
}
