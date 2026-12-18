import CryptoKit
import Foundation
import HermesBotUI
import HermesKit

/// A bookmark on the owning profile. The file stays on Hermes, where that bot
/// and its scheduled jobs can read it and atomically replace it in place.
public struct SpacePanel: Identifiable, Hashable, Sendable {
    public let botID: Bot.ID
    public let path: String
    public let title: String
    public let saved: Date
    public var id: String { botID + "\n" + path }
    static let key = "spaces"
    static let limit = 24
    static let byteLimit = 2_000_000

    public static func suggestedTitle(path: String) -> String {
        let stem = (ReplyFormat.name(of: path) as NSString).deletingPathExtension
        let words = stem.split { $0 == "-" || $0 == "_" || $0.isWhitespace }.joined(separator: " ")
        let title = words.isEmpty ? stem : words.capitalized
        var remaining = 240
        return String(title.prefix { character in
            remaining -= character.utf8.count
            return remaining >= 0
        })
    }

    /// A page must be present exactly once both live and in the stored answer
    /// to this submission. Never infer one from an earlier turn or tool result.
    static func preview(for message: String, after row: Int, reply: String, in messages: [ChatMessage]) -> String? {
        let fresh = messages.suffix(from: messages.lastIndex(where: { $0.id <= row }).map { $0 + 1 } ?? 0)
        guard let first = fresh.first, first.isPersons, first.displayKind != "steer", first.text == message,
              !fresh.dropFirst().contains(where: { $0.role == "user" }),
              let last = fresh.last, last.role == "assistant", !last.isHidden, last.toolCalls.isEmpty else { return nil }
        func pages(_ text: String) -> [String] {
            ReplyFormat.blocks(of: text).compactMap { $0.kind == .page ? $0.text : nil }
        }
        let live = pages(reply)
        guard live.count == 1, pages(last.text) == live,
              !fresh.dropLast().contains(where: { $0.role == "assistant" && !pages($0.text).isEmpty }) else { return nil }
        return live.first
    }

    /// Recovers a single visible Space preview from stored messages when a confirmed
    /// creation turn finished while the app was backgrounded or offline.
    static func storedPreview(for message: String, after row: Int, in messages: [ChatMessage]) -> String? {
        let fresh = messages.suffix(from: messages.lastIndex(where: { $0.id <= row }).map { $0 + 1 } ?? 0)
        guard let first = fresh.first, first.isPersons, first.displayKind != "steer", first.text == message,
              !fresh.dropFirst().contains(where: { $0.role == "user" }),
              let last = fresh.last, last.role == "assistant", !last.isHidden, last.toolCalls.isEmpty else { return nil }
        func pages(_ text: String) -> [String] {
            ReplyFormat.blocks(of: text).compactMap { $0.kind == .page ? $0.text : nil }
        }
        let found = pages(last.text)
        guard found.count == 1,
              !fresh.dropLast().contains(where: { $0.role == "assistant" && !pages($0.text).isEmpty }) else { return nil }
        return found.first
    }

    func validated(with file: GatewayClient.File) -> Self? {
        let type = file.type.prefix(while: { $0 != ";" }).trimmingCharacters(in: .whitespaces).lowercased()
        guard file.data.count <= Self.byteLimit, ["", "text/html", "application/xhtml+xml", "application/octet-stream"].contains(type),
              let html = String(data: file.data, encoding: .utf8), !html.utf8.contains(0) else { return nil }
        let info = PageFiles.pageInfo(in: html)
        guard info.hasMarkup else { return nil }
        guard let name = info.title, !name.contains("<") else { return self }
        let decoded = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
        return Self(botID: botID, path: path, title: decoded, saved: saved) ?? self
    }

    public init?(botID: Bot.ID, path: String, title: String, saved: Date = .now) {
        // Paths can come from a bot, and later appear in an editable request.
        // Reject control characters, Hermes context references and URL schemes.
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " /_-().~"))
        guard !botID.isEmpty, path.utf8.count <= 512, path.unicodeScalars.allSatisfy(allowed.contains),
              !path.split(separator: "/").contains(".."),
              ["html", "htm"].contains((path as NSString).pathExtension.lowercased()),
              saved.timeIntervalSince1970.isFinite else { return nil }
        let name = ShownText.visible(title, oneLine: true).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 240 else { return nil }
        self.botID = botID
        self.path = path
        self.title = name
        self.saved = Date(timeIntervalSince1970: saved.timeIntervalSince1970)
    }

    static func read(_ notes: JSONValue?, botID: Bot.ID) -> [Self] {
        guard case .object(let map)? = notes?[key] else { return [] }
        return map.compactMap { path, row in
            guard let name = row["title"]?.stringValue, let time = row["saved"]?.numberValue else { return nil }
            return Self(botID: botID, path: path, title: name, saved: Date(timeIntervalSince1970: time))
        }.sorted { $0.saved == $1.saved ? $0.id < $1.id : $0.saved > $1.saved }
    }

    /// Only the order lives on the main bot. The same file saved again is a
    /// new bookmark, and no other profile's path or title goes into these notes.
    private static let orderKey = "spaceOrder"
    fileprivate var orderID: String {
        let key = id + "\n" + String(saved.timeIntervalSince1970.bitPattern)
        return Data(SHA256.hash(data: Data(key.utf8)).prefix(15)).base64EncodedString()
    }

    fileprivate static func order(on main: Bot?) -> [String] {
        guard case .array(let ids)? = main?.uiMeta["hermes-bot"]?[orderKey] else { return [] }
        return ids.compactMap(\.stringValue)
    }

    fileprivate static func ordered(in bots: [Bot]) -> [Self] {
        let panels = bots.flatMap(\.spacePanels)
            .sorted { $0.saved == $1.saved ? $0.id < $1.id : $0.saved > $1.saved }
        let ids = order(on: bots.first(where: \.isDefault))
        guard !ids.isEmpty else { return panels }
        // Only a bookmark on its owner can supply a card. New ones come
        // first, newest first, until the next move includes them.
        var remaining = Dictionary(panels.map { ($0.orderID, $0) }, uniquingKeysWith: { first, _ in first })
        let placed = ids.compactMap { remaining.removeValue(forKey: $0) }
        let new = Set(remaining.values)
        return panels.filter(new.contains) + placed
    }

    struct Move {
        let panel: SpacePanel
        let crossed: [SpacePanel]
        let down: Bool

        /// Reapply just the move to the latest order on every revision retry.
        /// If the destination disappeared, use the next card we crossed.
        func apply(to notes: inout [String: JSONValue], bots: [Bot]) -> Bool {
            var fresh = SpacePanel.ordered(in: bots)
            guard let from = fresh.firstIndex(of: panel) else { return false }
            fresh.remove(at: from)
            let live = Set(fresh)
            guard let neighbor = crossed.first(where: live.contains),
                  let index = fresh.firstIndex(of: neighbor) else { return false }
            fresh.insert(panel, at: down ? index + 1 : index)
            notes[orderKey] = .array(fresh.map { .string($0.orderID) })
            return true
        }
    }

    struct Change {
        let panel: SpacePanel
        let adding: Bool
        var onlyIfNew = false

        func apply(to notes: inout [String: JSONValue]) {
            var map: [String: JSONValue] = [:]
            if case .object(let existing)? = notes[key] { map = existing }
            if adding {
                // Check again on every fresh merge, including after a revision conflict.
                if onlyIfNew, map[panel.path] != nil { return }
                guard map.count < SpacePanel.limit || map[panel.path] != nil else { return }
                map[panel.path] = .object(["title": .string(panel.title), "saved": .number(panel.saved.timeIntervalSince1970)])
            } else {
                // A newer bookmark for the same file can arrive before Undo.
                guard map[panel.path]?["saved"]?.numberValue == panel.saved.timeIntervalSince1970,
                      map[panel.path]?["title"]?.stringValue == panel.title else { return }
                map.removeValue(forKey: panel.path)
            }
            notes[key] = map.isEmpty ? nil : .object(map)
        }
    }
}

extension Bot {
    public var spacePanels: [SpacePanel] {
        SpacePanel.read(uiMeta["hermes-bot"], botID: id)
    }
}

extension RosterModel {
    public var spacePanels: [SpacePanel] {
        SpacePanel.ordered(in: bots.filter { !deleting.contains($0.id) })
    }

    public var canMoveSpaces: Bool {
        mainBot != nil && !cannotEditBots && !mainNotesRefused && !spaceOrderRefused
    }

    /// The destination is the card's final zero-based index in spacePanels.
    public func moveSpace(_ panel: SpacePanel, to index: Int, in load: Int) async -> Bool {
        guard load == loadCount, canMoveSpaces, let main = mainBot else { return false }
        let panels = spacePanels
        guard panels.indices.contains(index), let from = panels.firstIndex(of: panel) else { return false }
        guard from != index else { return true }
        let down = index > from
        let crossed = down ? Array(panels[(from + 1)...index].reversed()) : Array(panels[index..<from])
        let change = NotesChange(spaceMove: .init(panel: panel, crossed: crossed, down: down))
        let saved = await saveInTurn(change, forBot: main.id, in: load).value
        guard load == loadCount else { return false }
        guard case .done = saved else {
            if case .refused = saved { spaceOrderRefused = true }
            if case .gone = saved { await refreshBots() }
            return false
        }
        // A save updates the main bot locally. Another owner's bookmarks may
        // also have changed since we last looked.
        if SpacePanel.order(on: mainBot) != spacePanels.map(\.orderID) { await refreshBots() }
        return load == loadCount && spacePanels.contains(panel)
    }

    /// Merge one pin with the latest profile notes on the gateway, including
    /// changes by other devices. Removing a pin never deletes the underlying file.
    public func keepPanel(_ panel: SpacePanel, adding: Bool, in load: Int) async -> Bool {
        await keepPanel(panel, adding: adding, in: load, onlyIfNew: false)
    }

    private func keepPanel(_ panel: SpacePanel, adding: Bool, in load: Int, onlyIfNew: Bool) async -> Bool {
        guard load == loadCount, !deleting.contains(panel.botID),
              bots.contains(where: { $0.id == panel.botID }) else { return false }
        let change = NotesChange(panel: .init(panel: panel, adding: adding, onlyIfNew: onlyIfNew))
        guard case .done = await saveInTurn(change, forBot: panel.botID, in: load).value,
              load == loadCount, !deleting.contains(panel.botID),
              let bot = bots.first(where: { $0.id == panel.botID }) else { return false }
        if onlyIfNew { return bot.spacePanels.contains(panel) }
        return bot.spacePanels.contains(where: { $0.path == panel.path }) == adding
    }

    /// Read directly from the owning chat. A cached inline preview might be
    /// from before the file was written. No scripts or sibling files are loaded.
    public func keepNewSpace(at path: String, for bot: Bot, in load: Int) async -> SpacePanel? {
        func current() -> Bool {
            load == loadCount && !Task.isCancelled && !deleting.contains(bot.id)
                && bots.contains { $0.id == bot.id && $0.chat?.id == bot.chat?.id && !$0.spacePanels.contains { $0.path == path } }
        }
        guard current(), let chat = bot.chat,
              let proposed = SpacePanel(botID: bot.id, path: path, title: SpacePanel.suggestedTitle(path: path)),
              let connection = try? await client(in: load), current(),
              let file = try? await connection.file(at: path, forBot: bot.name, inChat: chat.id, limit: SpacePanel.byteLimit),
              current(), let panel = await Task.detached(operation: { proposed.validated(with: file) }).value,
              current(), await keepPanel(panel, adding: true, in: load, onlyIfNew: true) else { return nil }
        Telemetry.shared.record(.spacesCreated(kind: .page))
        return panel
    }

    /// Revalidate a single bookmark without touching chat history, read marks or
    /// the inline preview cache. No web view ever receives the gateway client.
    public func panelSource(_ panel: SpacePanel, in load: Int) async throws -> String {
        guard load == loadCount, let bot = bots.first(where: { $0.id == panel.botID }),
              bot.spacePanels.contains(panel), !deleting.contains(bot.id) else { throw CancellationError() }
        let connection = try await client(in: load)
        let target = ChatTarget(bot)
        let file = try await connection.file(at: panel.path, forBot: bot.name,
                                             inChat: target.storedChat?.id, limit: SpacePanel.byteLimit)
        try Task.checkCancellation()
        guard load == loadCount, spacePanels.contains(panel) else { throw CancellationError() }
        guard let html = String(data: file.data, encoding: .utf8),
              !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return html
    }
}
