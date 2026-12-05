import Foundation

/// What one bot said to another. Hermes puts it in the receiving bot's chat as a message from
/// the person, marked only by how it opens (`tools/message_agent_tool.py`: "Message from 🤖
/// <name> (@<handle>): ", then "[no reply needed] " when the sender wants none), and its own
/// app tells it apart the same way (`A2A_RE` in `apps/desktop/src/plugins/hermes-bots/
/// row-helpers.ts`). Read so here, so it is shown as the other bot's and never as the person's.
public struct BotMessage: Sendable, Equatable {
    /// The sender's name as it signed, which is the name people know it by.
    public let name: String
    /// The sender's handle, without its @. The main bot signs as `hermes`. Empty for a message
    /// in the older shape, which names no handle.
    public let handle: String
    /// The connection the sender is on, when it is a bot of another gateway: Hermes signs a
    /// relayed message `(@handle@connection)` so an answer finds its way back
    /// (`qualify_sender_stamp` in `bots/relay.py`).
    public let connection: String?
    /// False when the sender said it wants no answer.
    public let wantsReply: Bool
    /// What it said, without the signature and without the request's terms.
    public let words: String
    /// What its answer must keep to and what the sender needs back, where the sender said:
    /// Hermes writes them after the message as lines of their own (`_envelope` in
    /// `tools/message_agent_tool.py`: "Constraints: …", "Reply needed: …"). They are one bot
    /// telling another how to answer, so they are read apart from what was said, and not shown.
    public let constraints: String?
    public let expecting: String?

    public init(name: String, handle: String, connection: String? = nil, wantsReply: Bool, words: String, constraints: String? = nil, expecting: String? = nil) {
        self.constraints = constraints
        self.expecting = expecting
        self.name = name
        self.handle = handle
        self.connection = connection
        self.wantsReply = wantsReply
        self.words = words
    }

    static let opening = "Message from 🤖 "
    /// `NO_REPLY_MARKER` in Hermes's `bots/roster_probe.py`.
    static let noReply = "[no reply needed]"

    /// The message a user row holds, or nil for anything else. The signature must be whole:
    /// the opening, a name, and a handle of the shape a bot's id has, in brackets before the
    /// colon, with the sender's connection after a second @ when it is on another gateway. A
    /// name may hold brackets of its own, so the handle is the first that fits. Rows an older
    /// Hermes stored open `[Message from agent '<name>']`, as its own app still reads
    /// (`AGENT_MESSAGE_RE` in `user-message.tsx`).
    public static func read(_ text: String) -> BotMessage? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let old = text.prefixMatch(of: /\[Message\ from\ agent\ '([^'\n]{1,64})'\]/) {
            return said(String(text[old.range.upperBound...]), name: String(old.1), handle: "", connection: nil)
        }
        guard text.hasPrefix(opening) else { return nil }
        let rest = text.dropFirst(opening.count)
        // A signature is one line.
        let line = rest.prefix { $0 != "\n" }
        guard let match = line.firstMatch(of: /[ ]\(@([a-z0-9][a-z0-9_-]{0,63})(?:@([A-Za-z0-9][A-Za-z0-9_-]{0,63}))?\):(?:[ ]|$)/) else { return nil }
        let name = line[..<match.range.lowerBound].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        return said(String(rest[match.range.upperBound...]), name: name, handle: String(match.1), connection: match.2.map(String.init))
    }

    /// The words after a signature: the mark that no answer is wanted taken off, and the
    /// space around them, but not what a first line is indented by, which may make it code.
    private static func said(_ body: String, name: String, handle: String, connection: String?) -> BotMessage? {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        var words = Substring(body)
        let unmarked = words.drop(while: \.isWhitespace)
        // The mark stands alone: Hermes writes a space after it.
        let afterMark = unmarked.dropFirst(noReply.count)
        let wantsReply = !(unmarked.hasPrefix(noReply) && (afterMark.first?.isWhitespace ?? true))
        if !wantsReply { words = afterMark }
        // Blank lines before the words go, and so do spaces before the first of them, unless
        // they indent it as code.
        while let end = words.firstIndex(where: \.isNewline), words[..<end].allSatisfy(\.isWhitespace) {
            words = words[words.index(after: end)...]
        }
        let indent = words.prefix { $0 == " " || $0 == "\t" }
        if !indent.contains("\t"), indent.count < 4 { words = words.dropFirst(indent.count) }
        while let last = words.last, last.isWhitespace { words = words.dropLast() }
        let (said, constraints, expecting) = terms(in: String(words))
        return BotMessage(name: name, handle: handle, connection: connection, wantsReply: wantsReply, words: said, constraints: constraints, expecting: expecting)
    }

    /// The message with the terms Hermes put after it taken off: a last block, after a blank
    /// line, of "Constraints: …" and "Reply needed: …" in that order, either or both, and
    /// nothing else. Hermes writes each as the sender gave it, so one may run over several
    /// lines: what follows a label is its own until the next label. A message that is only
    /// such lines is left as words.
    static func terms(in words: String) -> (words: String, constraints: String?, expecting: String?) {
        guard let gap = words.range(of: "\n\n", options: .backwards) else { return (words, nil, nil) }
        let lines = words[gap.upperBound...].split(separator: "\n", omittingEmptySubsequences: false)
        let asks = "Reply needed: ", limits = "Constraints: "
        guard let first = lines.first, first.hasPrefix(limits) || first.hasPrefix(asks) else { return (words, nil, nil) }
        // Where what is needed back begins: at the top, or after the constraints' lines.
        let turn = first.hasPrefix(asks) ? 0 : lines.firstIndex { $0.hasPrefix(asks) }
        func value(_ part: ArraySlice<Substring>, _ label: String) -> String? {
            guard let head = part.first, head.hasPrefix(label) else { return nil }
            let text = ([head.dropFirst(label.count)] + part.dropFirst()).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        let constraints = first.hasPrefix(limits) ? value(lines[..<(turn ?? lines.count)], limits) : nil
        let expecting = turn.flatMap { value(lines[$0...], asks) }
        let said = words[..<gap.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        // Each label that is there must have something after it, or these are words.
        guard !said.isEmpty, constraints != nil || !first.hasPrefix(limits), expecting != nil || turn == nil,
              constraints != nil || expecting != nil else { return (words, nil, nil) }
        return (said, constraints, expecting)
    }

    /// The bot that sent it, among those on the gateway. The main bot signs as `hermes` unless
    /// another bot has that id (`_handle` in `bots/roster_probe.py`).
    public func sender(among bots: [Bot]) -> Bot? {
        // A bot of another gateway is none of these, whatever it is called there; and the
        // older shape gave a name, not a handle.
        guard connection == nil, !handle.isEmpty else { return nil }
        if let bot = bots.first(where: { $0.id == handle }) { return bot }
        return handle == "hermes" ? bots.first(where: \.isDefault) : nil
    }

    /// A roster's line for a chat that ends with one: who said it and what, without the signature.
    public static func preview(_ text: String) -> String? {
        guard let message = read(text) else { return nil }
        return message.words.isEmpty ? message.name : "\(message.name): \(message.words)"
    }
}
