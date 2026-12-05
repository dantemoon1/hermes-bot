import AppKit
import HermesBotUI
import HermesKit
import SwiftUI

/// The bots a handle in a chat may name: by the handle each answers to, as Hermes gives it
/// (its id, and `hermes` for the main bot unless another bot has that id).
struct MentionBook: Equatable {
    struct Entry: Hashable, Sendable {
        let id: String
        let name: String
        let look: AvatarLook
    }

    var byHandle: [String: Entry] = [:]
    /// A group's messages: a handle is read as Hermes routes it there, the whole run of
    /// letters, digits, `.`, `_`, `:` and `-`, so "@garden.east" and "@garden:" are not
    /// Garden, and are left as typed.
    var wholeNames = false

    static let none = MentionBook()
}

/// Marks the words that stand for a bot named by its handle, so they are drawn with its face.
enum MentionKey: AttributedStringKey {
    typealias Value = MentionBook.Entry
    static let name = "hermesbot.mention"
}

/// A handle written in a chat ("@garden") is drawn as the bot it names: its small face and
/// its name in bold, with nothing behind them.
/// Only a handle that is a bot on the gateway; anything else stays as typed. What is copied
/// with the Copy button is the message as written, handle and all.
@MainActor
enum Mentions {
    /// The address a bot's name in the text leads to: a click on it goes to that bot's chat.
    static func link(to id: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = "bot"
        parts.path = "/" + id
        return parts.url
    }

    /// The bot such an address names.
    static func bot(of link: URL) -> String? {
        guard link.scheme == scheme, link.host() == "bot" else { return nil }
        let id = String(link.path().dropFirst())
        return id.isEmpty ? nil : id
    }

    private static let scheme = "hermesbot"

    /// The text with each handle of a bot's put as that bot's name, marked for its face.
    /// Not inside code, and not where the @ follows a letter (an address, a path).
    static func drawn(_ text: AttributedString, _ book: MentionBook) -> AttributedString {
        guard !book.byHandle.isEmpty else { return text }
        let plain = Array(text.characters)
        guard plain.contains("@") else { return text }
        // Found from the end, so the places before each stay where they were.
        var found: [(from: Int, to: Int, entry: MentionBook.Entry)] = []
        var place = 0
        while place < plain.count {
            defer { place += 1 }
            guard plain[place] == "@", place == 0 || !isPartOfWord(plain[place - 1]),
                  place + 1 < plain.count, plain[place + 1].isASCII, plain[place + 1].isLetter || plain[place + 1].isNumber else { continue }
            var end = place + 1
            while end < plain.count, isHandle(plain[end]) { end += 1 }
            // A bot of another machine ("@garden@mini") is not the bot here of that name.
            if end < plain.count, plain[end] == "@" { continue }
            if book.wholeNames {
                var whole = end
                while whole < plain.count, isHandle(plain[whole]) || ".:".contains(plain[whole]) { whole += 1 }
                guard whole == end, let entry = book.byHandle[String(plain[(place + 1)..<end]).lowercased()] else {
                    place = max(place, whole - 1)
                    continue
                }
                found.append((place, end, entry))
                place = end - 1
                continue
            }
            // A handle may end in a hyphen, and so may a sentence's dash after one: the
            // whole of it first, then without the hyphens at its end.
            var entry = book.byHandle[String(plain[(place + 1)..<end]).lowercased()]
            while entry == nil, end > place + 2, plain[end - 1] == "-" {
                end -= 1
                entry = book.byHandle[String(plain[(place + 1)..<end]).lowercased()]
            }
            guard let entry else { continue }
            found.append((place, end, entry))
            place = end - 1
        }
        guard !found.isEmpty else { return text }
        var text = text
        for mention in found.reversed() {
            let from = text.characters.index(text.startIndex, offsetBy: mention.from)
            let to = text.characters.index(text.startIndex, offsetBy: mention.to)
            // Shown exactly as written where it is code.
            if text[from..<to].runs.contains(where: { $0.inlinePresentationIntent?.contains(.code) == true }) { continue }
            var name = AttributedString(mention.entry.name, attributes: text[from..<to].runs.first?.attributes ?? AttributeContainer())
            name.inlinePresentationIntent = (name.inlinePresentationIntent ?? []).union(.stronglyEmphasized)
            name[MentionKey.self] = mention.entry
            text.replaceSubrange(from..<to, with: name)
        }
        return text
    }

    /// The blocks of a message with their handles drawn so. Code, files, pages and tables
    /// are left as they are.
    static func drawn(_ blocks: [StyledBlock], _ book: MentionBook) -> [StyledBlock] {
        guard !book.byHandle.isEmpty, blocks.contains(where: { $0.raw.contains("@") }) else { return blocks }
        return blocks.map { block in
            switch block.kind {
            // A quote is drawn by other means, which could not set a face in it.
            case .code, .file, .page, .table, .quote: return block
            default:
                var block = block
                block.text = drawn(block.text, book)
                return block
            }
        }
    }

    /// What a bot's id is made of (`^[a-z0-9][a-z0-9_-]{0,63}$`): a full stop or a colon
    /// after a handle is the sentence's, never the handle's.
    private static func isHandle(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || "_-".contains(character))
    }

    /// The character before an @ makes it part of something longer: an address, a path.
    private static func isPartOfWord(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || "._:@/-".contains(character)
    }

    private struct FaceKey: Hashable {
        let look: AvatarLook
        let side: Int
        let dark: Bool
    }

    private static var faces: [FaceKey: NSTextAttachment] = [:]

    /// A bot's face as a picture to set in a line of text. The same one each time for a
    /// look, size and appearance: text holding a new attachment is other text to AppKit,
    /// which compares them by which they are, so a redraw would lay the whole of it out again.
    static func face(_ look: AvatarLook, side: CGFloat, dark: Bool) -> NSTextAttachment? {
        let key = FaceKey(look: look, side: Int((side * 2).rounded()), dark: dark)
        if let kept = faces[key] { return kept }
        let renderer = ImageRenderer(content: BotAvatar(look, size: side).environment(\.colorScheme, dark ? .dark : .light))
        renderer.scale = 2
        guard let image = renderer.nsImage else { return nil }
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(x: 0, y: -(side * 0.18).rounded(), width: side, height: side)
        if faces.count > 400 { faces.removeAll() }
        faces[key] = attachment
        return attachment
    }
}

extension RosterModel {
    /// The handle a bot answers to: its id, and `hermes` for the main bot unless another
    /// bot has that id (`_handle` in Hermes's `bots/roster_probe.py`).
    func handle(of bot: Bot) -> String {
        bot.isDefault && !bots.contains(where: { $0.id == "hermes" }) ? "hermes" : bot.id
    }

    /// The bots a handle in a chat may name.
    var mentionBook: MentionBook {
        var book = MentionBook()
        for bot in bots where !deleting.contains(bot.id) {
            book.byHandle[handle(of: bot).lowercased()] = .init(id: bot.id, name: bot.title, look: look(for: bot))
        }
        return book
    }

    /// The bots a handle in a group's messages may name. There a handle is a seat's, which
    /// need not be the bot's id: a group made elsewhere may seat a bot under any handle, so
    /// the group's own seats come first, and a seat of a bot that is not on this gateway
    /// names no bot here, even where a bot here has that handle for its id.
    func mentionBook(in group: GroupChat) -> MentionBook {
        var book = mentionBook
        book.wholeNames = true
        // In a group these two mean every bot, whatever bot here has one for its id.
        book.byHandle["all"] = nil
        book.byHandle["everyone"] = nil
        let here = Dictionary(bots.filter { !deleting.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for member in group.members {
            let handle = member.handle.lowercased()
            guard !handle.isEmpty else { continue }
            if let bot = here[member.profile] {
                book.byHandle[handle] = .init(id: bot.id, name: bot.title, look: look(for: bot))
            } else {
                book.byHandle[handle] = nil
            }
        }
        return book
    }

    /// The other bots to offer when a handle is being typed in a bot's chat: those whose
    /// handle or name starts with what is typed, in the roster's order.
    func mentionChoices(for typed: String, in target: ChatTarget) -> [Bot] {
        guard case .bot(let own) = target.kind else { return [] }
        let typed = typed.lowercased()
        return bots.filter { bot in
            bot.id != own.id && !deleting.contains(bot.id)
                && (typed.isEmpty || handle(of: bot).lowercased().hasPrefix(typed) || bot.title.lowercased().hasPrefix(typed))
        }
    }
}
