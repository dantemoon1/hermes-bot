import Foundation
import HermesBotUI
import HermesKit
import SwiftUI

/// Finding words in the chat showing: only what has been read in and is on screen. The
/// gateway has no way to search a chat, so nothing older than that is looked through.
public enum ChatFind {
    /// Where to scroll for a part of a message: one of its blocks. Every chat screen tags
    /// blocks with it, so a find, a card link or a decision lands on the same row.
    public static func partID(_ item: TranscriptItem.ID, _ block: Int) -> String { "\(item)#\(block)" }

    /// One place the words were found: in which message, which block of it, which cell
    /// of a table if it is one, and which of the finds in that text.
    public struct Match: Equatable, Hashable, Sendable {
        public let item: TranscriptItem.ID
        public let block: Int
        public var cell: Int?
        public let index: Int

        public init(item: TranscriptItem.ID, block: Int, cell: Int? = nil, index: Int) {
            self.item = item
            self.block = block
            self.cell = cell
            self.index = index
        }
    }

    /// The words as typed, less space at either end. Nothing to find when that is empty.
    public static func needle(_ query: String) -> String? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return needle.isEmpty ? nil : needle
    }

    /// Where the words are in a text, in order and not overlapping. Capitals and accents
    /// make no difference.
    public static func ranges(of query: String, in text: AttributedString) -> [Range<AttributedString.Index>] {
        guard let needle = needle(query) else { return [] }
        var found: [Range<AttributedString.Index>] = []
        var from = text.startIndex
        while from < text.endIndex, let range = text[from...].range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) {
            guard !range.isEmpty else { break }
            found.append(range)
            from = range.upperBound
        }
        return found
    }

    /// Every find in the chat, from the top down: message by message, block by block,
    /// cell by cell. Pictures, files, pages and rules have no words to find.
    public static func matches(of query: String, in messages: [(id: TranscriptItem.ID, blocks: [StyledBlock])]) -> [Match] {
        guard needle(query) != nil else { return [] }
        var found: [Match] = []
        for message in messages {
            for block in message.blocks {
                switch block.kind {
                case .paragraph, .heading, .item, .code, .quote:
                    found += ranges(of: query, in: block.text).indices.map { Match(item: message.id, block: block.id, index: $0) }
                case .table:
                    for (cell, text) in block.cells.joined().enumerated() {
                        found += ranges(of: query, in: text).indices.map { Match(item: message.id, block: block.id, cell: cell, index: $0) }
                    }
                case .rule, .file, .page, .wallet:
                    break
                }
            }
        }
        return found
    }

    /// The finds in a text marked: each with a quiet grey behind it, and the one gone to
    /// with the colour of a selection.
    public static func marked(_ text: AttributedString, query: String, current: Int?, theme: Theme) -> AttributedString {
        var text = text
        for (index, range) in ranges(of: query, in: text).enumerated() {
            text[range].backgroundColor = index == current ? theme.findCurrent : theme.findMatch
        }
        return text
    }

    /// A message's blocks with the finds in them marked. The same blocks when nothing is
    /// being looked for. `bubble` is the colour of the person's bubble, for theirs
    /// (`markedOnBubble`).
    public static func marked(_ blocks: [StyledBlock], in item: TranscriptItem.ID, query: String, current: Match?, theme: Theme, on bubble: AvatarColor? = nil) -> [StyledBlock] {
        guard needle(query) != nil else { return blocks }
        func marked(_ text: AttributedString, query: String, current: Int?, theme: Theme) -> AttributedString {
            if let bubble { return markedOnBubble(text, query: query, current: current, bubble: bubble, theme: theme) }
            return ChatFind.marked(text, query: query, current: current, theme: theme)
        }
        return blocks.map { block in
            var block = block
            let here = current.flatMap { $0.item == item && $0.block == block.id ? $0 : nil }
            switch block.kind {
            case .table:
                block.showsSearchMatches = block.presentation != nil
                var at = 0
                block.cells = block.cells.map { row in
                    row.map { cell in
                        defer { at += 1 }
                        return marked(cell, query: query, current: here?.cell == at ? here?.index : nil, theme: theme)
                    }
                }
            case .rule, .file, .page, .wallet:
                break
            default:
                block.text = marked(block.text, query: query, current: here?.cell == nil ? here?.index : nil, theme: theme)
            }
            return block
        }
    }

    /// The find a step on from the one gone to, going round at the ends. The first, with
    /// none gone to yet.
    public static func step(_ by: Int, from current: Match?, in all: [Match]) -> Match? {
        guard !all.isEmpty else { return nil }
        guard let current, let at = all.firstIndex(of: current) else { return by < 0 ? all.last : all.first }
        return all[(at + by + all.count) % all.count]
    }

    /// The blocks a message shows its words in, as its bubble lays them out. None for a
    /// date, a line about tools used or a notice of background work, which are not looked through.
    @MainActor
    public static func shownBlocks(of item: TranscriptItem, in chat: ChatModel) -> [StyledBlock]? {
        let text: String
        switch item {
        case .bot(_, let said): text = said
        // As the bubble has it: a stored message without what was attached.
        case .user(let id, let sent):
            let words = id < 0 ? sent : chat.parts(of: sent).words
            text = ChatRequest.split(words)?.body ?? words
        case .fromBot(_, let message): text = message.words
        case .date, .activity, .notice: return nil
        }
        guard !text.isEmpty else { return nil }
        return chat.styled[item.id] ?? [StyledBlock(id: 0, kind: .paragraph, raw: text, text: AttributedString(text))]
    }
}

public extension ChatFind {
    /// A message's words in the person's coloured bubble, marked. The page's
    /// quiet grey would vanish on a dark bubble, so there a find takes the bubble's own
    /// (`AvatarColor.findMatch`); the one gone to keeps the selection colour, with the page's colour
    /// of words so it reads whatever the bubble's colour.
    static func markedOnBubble(_ text: AttributedString, query: String, current: Int?, bubble: AvatarColor, theme: Theme) -> AttributedString {
        var text = marked(text, query: query, current: current, theme: theme)
        for run in text.runs {
            if run.backgroundColor == theme.findCurrent {
                text[run.range].foregroundColor = theme.text
            } else if run.backgroundColor == theme.findMatch {
                text[run.range].backgroundColor = bubble.findMatch(theme.isDark ? .dark : .light)
            }
        }
        return text
    }
}
