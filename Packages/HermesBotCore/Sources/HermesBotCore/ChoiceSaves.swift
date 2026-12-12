import Foundation
import HermesKit

/// Something chosen on screen and saved on the gateway, with several saves possibly on their
/// way at once, as a bot's face is in its details. Each choice is counted, so only the latest
/// one's answer changes what is shown: an earlier refusal never puts anything back over a later
/// choice, even one of the same value (A, then B, then A again). When the latest does not
/// stay, what is shown goes back to what the gateway is known to hold, never to an earlier
/// choice that may still be on its way.
public struct ChoiceSaves<Value: Equatable> {
    /// The value last asked for (or last put back), to tell a new choice from a repeat.
    public private(set) var asked: Value
    /// Saves still on their way.
    public private(set) var saving = 0
    private var made = 0

    public init(_ value: Value) { asked = value }

    /// A choice made on screen. Returns its number to settle it with, or nil when it is what
    /// was already asked for and nothing needs saving.
    public mutating func choose(_ value: Value) -> Int? {
        guard value != asked else { return nil }
        asked = value
        saving += 1
        made += 1
        return made
    }

    /// A save answered. Nil when a later choice has been made since, so nothing on screen
    /// changes; otherwise what to show: the choice when it stayed, else `held`, what the
    /// gateway holds now.
    public mutating func settle(_ choice: Int, kept: Bool, held: @autoclosure () -> Value) -> Value? {
        saving -= 1
        guard choice == made else { return nil }
        if kept { return asked }
        asked = held()
        return asked
    }

    /// The gateway's value moved from `old` to `new` (a save of this screen's landing, or a
    /// change from elsewhere). Returns what to show when the screen still showed `old` and
    /// nothing of its own is on its way; otherwise nil.
    public mutating func heard(_ old: Value, _ new: Value, shown: Value) -> Value? {
        guard saving == 0, shown == old, asked == old else { return nil }
        asked = new
        return new
    }
}

extension SignInStatus {
    /// What the provider step says when a browser sign-in has ended without connecting: it
    /// failed, ran out, or was cancelled or let go of on the gateway. Nil while it is still
    /// waiting, and once approved. Every ending says something, so the step never sits on
    /// "waiting" for a sign-in that is over.
    public var unfinished: String? {
        switch self {
        case .pending, .approved: nil
        case .failed(let message): message ?? "That sign-in didn't finish. Try again."
        case .expired: "That sign-in ran out. Try again."
        case .cancelled: "That sign-in was cancelled. Try again."
        }
    }
}
