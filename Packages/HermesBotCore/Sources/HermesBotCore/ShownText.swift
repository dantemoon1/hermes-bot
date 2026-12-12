import Foundation

/// Text a bot or the gateway gave, made safe to show: characters that turn the direction of
/// what follows, or hide, are written out as their code (⟨U+202E⟩) rather than acted on, so
/// a command or a name reads as it will act. Other control characters too; and where a thing
/// is one line (a folder, a site, a name), a line break is shown as ⏎. What is sent to the
/// gateway is never changed.
public enum ShownText {
    /// `prose` is a person's or a bot's sentences, where the joiners and breaks that writing
    /// systems and emoji need are kept; anywhere else (a command, a path, a name) they are
    /// written out, since they hide.
    public static func visible(_ text: String, oneLine: Bool, prose: Bool = false) -> String {
        var shown = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x09:
                shown.unicodeScalars.append(scalar)
            case 0x0A where !oneLine:
                shown.unicodeScalars.append(scalar)
            case 0x2028...0x2029 where !oneLine:
                shown += "\n"
            case 0x0A, 0x0D, 0x2028, 0x2029:
                shown += "⏎"
            case 0x200B...0x200D where prose:
                // Joins the parts of an emoji, or letters in Persian and Indic scripts.
                shown.unicodeScalars.append(scalar)
            case 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2069, 0x061C, 0xFEFF, 0x00AD:
                shown += String(format: "⟨U+%04X⟩", scalar.value)
            case 0x00...0x1F, 0x7F...0x9F:
                shown += String(format: "⟨U+%04X⟩", scalar.value)
            default:
                shown.unicodeScalars.append(scalar)
            }
        }
        return shown
    }
}
