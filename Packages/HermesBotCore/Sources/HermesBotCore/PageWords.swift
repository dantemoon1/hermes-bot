import Foundation

/// What a page may send its bot, as `PageFrame.Keeper` decides it, and what the stored chat
/// is read back by (`ChatModel.pageLines`).
public enum PageWords {
    /// The most a page may send at once, as in Hermes's own app; longer is refused, not cut.
    public nonisolated static let longest = 500

    /// Words a page could have sent: some, at most `longest` as a page's script counts
    /// them, and nothing the line under the page could not show as it is: no control
    /// character but a tab or line break, nothing unseen that shapes or hides text (a
    /// change of writing direction, a joiner, a tag character, a filler drawn as nothing),
    /// nothing unassigned. Not
    /// in the form of one of Hermes's own notices to the bot, either.
    public nonisolated static func mayBeSent(_ words: String) -> Bool {
        guard !words.isEmpty, words.utf16.count <= longest, !words.lowercased().hasPrefix("[system:") else { return false }
        var previous: Unicode.Scalar?
        for scalar in words.unicodeScalars {
            defer { previous = scalar }
            if scalar == "\n" || scalar == "\t" { continue }
            // The text or picture form of an emoji, right after it: seen, and no words.
            if scalar.value == 0xFE0E || scalar.value == 0xFE0F, previous?.properties.isEmoji == true { continue }
            // Drawn as nothing: Unicode's ignorables (a grapheme joiner, a Hangul filler, a
            // variation selector anywhere else), and the blank Braille pattern.
            if scalar.properties.isDefaultIgnorableCodePoint || scalar.value == 0x2800 { return false }
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: return false
            default: continue
            }
        }
        return true
    }
}
