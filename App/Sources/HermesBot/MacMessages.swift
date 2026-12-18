import Foundation
import HermesBotCore
import HermesKit
import SQLite3

/// Read the local Messages store for a Bot Chat request or paired lookup.
/// No watchers, copies, attachments or send commands. The file format is
/// private to Messages; an unknown schema fails the read.
enum MacMessages {
    struct Unavailable: Error {}
    struct TimedOut: Error {}
    typealias Chat = MacDirectory.Item

    static func choices() async throws -> [Chat] {
        try local().choices()
    }

    static func search(_ words: String, ids: [String]?) async throws -> [String] {
        try local().search(words, ids: ids)
    }

    static func query(_ lookup: MacLookup) async throws -> String {
        let lines = try local().query(lookup)
        return lines.isEmpty ? "No messages found." : lines.joined(separator: "\n")
    }

    static func decodeAttributedBody(_ data: Data) -> String? {
        AttributedBodyDecoder.decode(data)
    }

    private static func local() throws -> Reader {
        try Reader(url: FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Messages/chat.db"))
    }

    final class Reader {
        private let db: OpaquePointer
        private let deadline = ContinuousClock.now + .seconds(12)
        init(url: URL) throws {
            var handle: OpaquePointer?
            // Foundation shortens the per-user temporary directory to /var.
            let path = url.path.hasPrefix("/var/") ? "/private" + url.path : url.path
            guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
                  let handle else {
                sqlite3_close(handle)
                throw Unavailable()
            }
            db = handle
            sqlite3_busy_timeout(db, 300)
            sqlite3_progress_handler(db, 10000, { context in
                guard let context else { return 1 }
                let reader = Unmanaged<Reader>.fromOpaque(context).takeUnretainedValue()
                return Task.isCancelled || .now >= reader.deadline ? 1 : 0
            }, Unmanaged.passUnretained(self).toOpaque())
            guard sqlite3_db_readonly(db, "main") == 1,
                  sqlite3_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON; BEGIN", nil, nil, nil) == SQLITE_OK
            else { throw Unavailable() }
        }
        deinit { sqlite3_close(db) }

        private func rows(_ sql: String, parameters: [String] = [], visit: ([String]) throws -> Bool) throws {
            var query: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let query else { throw Unavailable() }
            defer { sqlite3_finalize(query) }
            for (i, value) in parameters.enumerated() {
                guard !value.contains("\0"), sqlite3_bind_text(query, Int32(i + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { throw Unavailable() }
            }
            while true {
                try Task.checkCancellation()
                guard .now < deadline else { throw Unavailable() }
                switch sqlite3_step(query) {
                case SQLITE_DONE: return
                case SQLITE_ROW:
                    let fields = try (0..<sqlite3_column_count(query)).map { index -> String in
                        guard let bytes = sqlite3_column_text(query, index),
                              sqlite3_column_bytes(query, index) <= 65_536,
                              let field = String(bytes: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(query, index))), encoding: .utf8), !field.isEmpty else { throw Unavailable() }
                        return field
                    }
                    if try !visit(fields) { return }
                default: throw Unavailable()
                }
            }
        }

        private static let title = "COALESCE(NULLIF(trim(c.display_name),''), NULLIF(c.chat_identifier,''), c.guid)"
        func choices() throws -> [Chat] {
            var list: [Chat] = []
            try rows("""
                SELECT c.guid, \(Self.title) FROM chat c
                WHERE c.guid IS NOT NULL AND c.guid <> '' AND c.is_archived = 0
                AND EXISTS (SELECT 1 FROM chat_message_join j WHERE j.chat_id=c.ROWID)
                ORDER BY 2 COLLATE NOCASE
                """) { row in
                guard list.count < 25000 else { throw Unavailable() }
                list.append(Chat(id: row[0], title: String(row[1].prefix(120))))
                return true
            }
            guard Set(list.map(\.id)).count == list.count else { throw Unavailable() }
            return list
        }

        func search(_ words: String, ids: [String]?) throws -> [String] {
            guard words.count <= 120 else { throw Unavailable() }
            var parameters = [String]()
            var scope = ""
            if let ids {
                guard !ids.isEmpty, ids.count <= 500 else { throw Unavailable() }
                let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                scope = " AND c.guid IN (\(placeholders))"
                var present = [String]()
                try rows("SELECT c.guid FROM chat c WHERE c.is_archived=0" + scope, parameters: ids) {
                    present.append($0[0])
                    return true
                }
                guard present.count == ids.count, Set(present) == Set(ids) else { throw Unavailable() }
                parameters += ids
            }
            var lines: [String] = []
            try rows("""
                SELECT \(Self.title), m.text FROM message m
                JOIN chat_message_join j ON j.message_id=m.ROWID
                JOIN chat c ON c.ROWID=j.chat_id
                WHERE c.is_archived=0 \(scope)
                AND m.text IS NOT NULL AND length(m.text)>0
                AND m.item_type=0 AND m.associated_message_type=0 AND m.date_retracted=0
                AND (m.is_from_me=0 OR m.is_sent=1)
                ORDER BY m.date DESC, m.ROWID DESC
                """, parameters: parameters) { row in
                let text = row[1]
                guard let hit = words.isEmpty || row[0].localizedCaseInsensitiveContains(words) ? (text.startIndex..<text.startIndex) : text.range(of: words, options: [.literal, .caseInsensitive]) else { return true }
                let start = text.index(hit.lowerBound, offsetBy: -45, limitedBy: text.startIndex) ?? text.startIndex
                let end = text.index(hit.upperBound, offsetBy: 45, limitedBy: text.endIndex) ?? text.endIndex
                let excerpt = text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
                let line = "\(row[0].prefix(70)) — \(excerpt)"
                guard line.utf8.count <= 1200 else { throw Unavailable() }
                lines.append(line)
                return lines.count < 3
            }
            return lines
        }

        // MARK: Rich message queries

        private struct MessageRow {
            let title: String
            let displayName: String
            let chatIdentifier: String
            let guid: String
            let handle: String?
            let isFromMe: Bool
            let date: Date
            let text: String?
            let attributedBody: Data?

            var names: [String] {
                [title, displayName, chatIdentifier, guid, handle ?? ""].filter { !$0.isEmpty }
            }
        }

        private static func cocoaDate(_ raw: Int64) -> Date {
            let seconds: Double
            if raw > 100_000_000_000 || raw < -100_000_000_000 {
                seconds = Double(raw) / 1_000_000_000
            } else {
                seconds = Double(raw)
            }
            return Date(timeIntervalSinceReferenceDate: seconds)
        }

        private static func columnText(_ statement: OpaquePointer, _ index: Int32) -> String? {
            guard sqlite3_column_type(statement, index) != SQLITE_NULL,
                  let bytes = sqlite3_column_text(statement, index) else { return nil }
            let count = Int(sqlite3_column_bytes(statement, index))
            guard count > 0, count <= 4_000_000 else { return nil }
            return String(bytes: UnsafeBufferPointer(start: bytes, count: count), encoding: .utf8)
        }

        private static func columnBlob(_ statement: OpaquePointer, _ index: Int32) -> Data? {
            guard sqlite3_column_type(statement, index) != SQLITE_NULL,
                  let bytes = sqlite3_column_blob(statement, index) else { return nil }
            let count = Int(sqlite3_column_bytes(statement, index))
            guard count > 0, count <= 4_000_000 else { return nil }
            return Data(bytes: bytes, count: count)
        }

        private func readRow(_ statement: OpaquePointer) -> MessageRow {
            let title = Self.columnText(statement, 0) ?? ""
            let displayName = Self.columnText(statement, 1) ?? ""
            let chatIdentifier = Self.columnText(statement, 2) ?? ""
            let guid = Self.columnText(statement, 3) ?? ""
            let handle = Self.columnText(statement, 4)
            let isFromMe = sqlite3_column_int(statement, 5) != 0
            let rawDate = sqlite3_column_int64(statement, 6)
            let text = Self.columnText(statement, 7)
            let attributed = Self.columnBlob(statement, 8)
            let resolvedTitle: String = {
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
                if !chatIdentifier.isEmpty { return chatIdentifier }
                return guid
            }()
            return MessageRow(title: resolvedTitle,
                              displayName: displayName,
                              chatIdentifier: chatIdentifier,
                              guid: guid,
                              handle: handle,
                              isFromMe: isFromMe,
                              date: Self.cocoaDate(rawDate),
                              text: text,
                              attributedBody: attributed)
        }

        func query(_ lookup: MacLookup) throws -> [String] {
            try Task.checkCancellation()
            let start = try lookup.start.map { try MacDate.parse($0, endOfDay: false) }
            let end = try lookup.end.map { try MacDate.parse($0, endOfDay: true) }
            if let start, let end, start > end { return [] }
            let words = lookup.words.trimmingCharacters(in: .whitespacesAndNewlines)
            let filter = lookup.filter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let limit = MacOutput.limit(lookup.limit, defaultValue: 30, maximum: 100)
            let hasLegacySeconds: Bool = {
                var check: OpaquePointer?
                guard sqlite3_prepare_v2(
                    db, "SELECT 1 FROM message WHERE date > 0 AND date < 100000000000 LIMIT 1", -1, &check, nil
                ) == SQLITE_OK, let check else { return false }
                defer { sqlite3_finalize(check) }
                return sqlite3_step(check) == SQLITE_ROW
            }()
            let orderClause = hasLegacySeconds
                ? "(CASE WHEN ABS(m.date) > 100000000000 THEN m.date / 1000000000.0 ELSE m.date END) DESC, m.ROWID DESC"
                : "m.date DESC, m.ROWID DESC"
            let sql = """
                SELECT
                  COALESCE(NULLIF(trim(c.display_name),''), NULLIF(c.chat_identifier,''), c.guid, ''),
                  COALESCE(c.display_name,''),
                  COALESCE(c.chat_identifier,''),
                  COALESCE(c.guid,''),
                  h.id,
                  m.is_from_me,
                  m.date,
                  m.text,
                  m.attributedBody
                FROM message m
                JOIN chat_message_join j ON j.message_id=m.ROWID
                JOIN chat c ON c.ROWID=j.chat_id
                LEFT JOIN handle h ON h.ROWID=m.handle_id
                WHERE c.is_archived=0
                AND m.item_type=0 AND m.associated_message_type=0 AND m.date_retracted=0
                AND (m.is_from_me=0 OR m.is_sent=1)
                ORDER BY \(orderClause)
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw Unavailable()
            }
            defer { sqlite3_finalize(statement) }
            var lines: [String] = []
            var used = 0
            let reserve = MacOutput.shortened.utf8.count
            while true {
                try Task.checkCancellation()
                guard .now < deadline else { throw TimedOut() }
                switch sqlite3_step(statement) {
                case SQLITE_INTERRUPT:
                    throw TimedOut()
                case SQLITE_DONE:
                    return lines
                case SQLITE_ROW:
                    let row = readRow(statement)
                    if let start, row.date < start {
                        return lines
                    }
                    if let end, row.date > end { continue }
                    if !filter.isEmpty,
                       !row.names.contains(where: { MacOutput.matches($0, filter) }) {
                        continue
                    }
                    let body: String? = {
                        if let text = row.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            return text
                        }
                        if let attributed = row.attributedBody,
                           let decoded = AttributedBodyDecoder.decode(attributed), !decoded.isEmpty {
                            return decoded
                        }
                        return nil
                    }()
                    guard let body else { continue }
                    if !words.isEmpty {
                        let fields = row.names + [body]
                        guard fields.contains(where: { MacOutput.matches($0, words) }) else { continue }
                    }
                    let chat = MacOutput.excerpt(row.title, maxChars: 200)
                    let sender: String
                    if row.isFromMe {
                        sender = "Me"
                    } else if let handle = row.handle?.trimmingCharacters(in: .whitespacesAndNewlines), !handle.isEmpty {
                        sender = MacOutput.flatten(handle)
                    } else {
                        sender = "Unknown"
                    }
                    let text = MacOutput.excerpt(body, maxChars: 1000)
                    let line = "[\(MacDate.stamp(row.date))] \(chat) (\(sender)): \(text)"
                    let addition = lines.isEmpty ? line.utf8.count : line.utf8.count + 1
                    if used + addition + reserve > MacOutput.maxBytes {
                        lines.append("[Output shortened]")
                        return lines
                    }
                    lines.append(line)
                    used += addition
                    if lines.count >= limit { return lines }
                default:
                    throw Unavailable()
                }
            }
        }
    }
}

// MARK: - Typedstream attributed body decoding

/// Decode the plain text from an Apple typedstream (`streamtyped`)
/// attributedBody blob without using NSUnarchiver. Only the first NSString
/// payload is extracted; malformed data returns nil rather than trapping.
enum AttributedBodyDecoder {
    static func decode(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return nil }
        for marker in [Array("NSString".utf8), Array("NSMutableString".utf8)] {
            var searchStart = 0
            while searchStart < bytes.count,
                  let range = firstRange(of: marker, in: bytes, from: searchStart) {
                if let decoded = decodeString(after: range.upperBound, in: bytes) {
                    return decoded
                }
                searchStart = range.lowerBound + 1
            }
        }
        return nil
    }

    private static func firstRange(of marker: [UInt8], in bytes: [UInt8], from start: Int) -> Range<Int>? {
        guard !marker.isEmpty, start >= 0, start <= bytes.count - marker.count else { return nil }
        var index = start
        let last = bytes.count - marker.count
        while index <= last {
            if bytes[index] == marker[0] {
                var matched = true
                if marker.count > 1 {
                    for offset in 1..<marker.count where bytes[index + offset] != marker[offset] {
                        matched = false
                        break
                    }
                }
                if matched { return index..<(index + marker.count) }
            }
            index += 1
        }
        return nil
    }

    private static func decodeString(after markerEnd: Int, in bytes: [UInt8]) -> String? {
        guard markerEnd >= 0, markerEnd < bytes.count else { return nil }
        // The class reference is followed by type tags ending in '+' before
        // the inline string length and UTF-8 bytes.
        let searchLimit = min(bytes.count, markerEnd + 24)
        var plusIndex: Int?
        var cursor = markerEnd
        while cursor < searchLimit {
            if bytes[cursor] == 0x2B {
                plusIndex = cursor
                break
            }
            cursor += 1
        }
        guard let plusIndex else { return nil }
        return decodeLengthAndText(startingAt: plusIndex + 1, in: bytes)
    }

    private static func readUInt16(_ bytes: [UInt8], _ index: Int) -> UInt64 {
        UInt64(bytes[index]) | UInt64(bytes[index + 1]) << 8
    }

    private static func readUInt32(_ bytes: [UInt8], _ index: Int) -> UInt64 {
        UInt64(bytes[index])
            | UInt64(bytes[index + 1]) << 8
            | UInt64(bytes[index + 2]) << 16
            | UInt64(bytes[index + 3]) << 24
    }

    private static func readUInt64(_ bytes: [UInt8], _ index: Int) -> UInt64 {
        var value: UInt64 = 0
        for offset in 0..<8 {
            value |= UInt64(bytes[index + offset]) << (8 * UInt64(offset))
        }
        return value
    }

    private static func decodeLengthAndText(startingAt start: Int, in bytes: [UInt8]) -> String? {
        guard start >= 0, start < bytes.count else { return nil }
        var cursor = start
        let first = bytes[cursor]
        var length: UInt64 = 0
        switch first {
        case 0x00..<0x80:
            length = UInt64(first)
            cursor += 1
        case 0x81:
            guard bytes.count - cursor >= 3 else { return nil }
            length = readUInt16(bytes, cursor + 1)
            cursor += 3
        case 0x82:
            guard bytes.count - cursor >= 5 else { return nil }
            length = readUInt32(bytes, cursor + 1)
            cursor += 5
        case 0x83:
            // Some producers encode the marker with an unsigned 64-bit length,
            // others with a 32-bit length. Pick the plausible width.
            if bytes.count - cursor >= 9 {
                let wide = readUInt64(bytes, cursor + 1)
                if wide > 0, wide <= UInt64(bytes.count - cursor - 9) {
                    length = wide
                    cursor += 9
                }
            }
            if cursor == start {
                guard bytes.count - cursor >= 5 else { return nil }
                length = readUInt32(bytes, cursor + 1)
                cursor += 5
            }
        default:
            return nil
        }
        guard length > 0, length <= UInt64(bytes.count - cursor) else { return nil }
        let end = cursor + Int(length)
        let payload = Data(bytes[cursor..<end])
        guard let text = String(data: payload, encoding: .utf8), !text.isEmpty else { return nil }
        return text
    }
}

func decodeAttributedBody(_ data: Data) -> String? {
    AttributedBodyDecoder.decode(data)
}
