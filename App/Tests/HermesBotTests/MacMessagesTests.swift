import Foundation
import HermesBotCore
import HermesKit
import SQLite3
import Testing
@testable import HermesBot

@MainActor struct MacMessagesTests {
    @Test func recentAndHistoricalPlainTextInAuthorizedChats() throws {
        let file = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var sqlite: OpaquePointer?
        try #require(sqlite3_open(file.path, &sqlite) == SQLITE_OK)
        let sql = """
            CREATE TABLE chat(guid TEXT, display_name TEXT, chat_identifier TEXT, is_archived INTEGER);
            CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER);
            CREATE TABLE message(text TEXT, date INTEGER, item_type INTEGER, associated_message_type INTEGER, date_retracted INTEGER, is_from_me INTEGER, is_sent INTEGER);
            INSERT INTO chat VALUES ('a','A','first',0),('b','B','second',0),('c','C','last',1);
            INSERT INTO message VALUES
            ('Dinner A',9900000000000000,0,0,0,0,1), ('Dinner B',9800000000000000,0,0,0,0,1),
            ('Dinner archived',9700000000000000,0,0,0,0,1), ('Dinner old',1,0,0,0,0,1),
            ('Dinner unsent',9900000000000000,0,0,0,1,0), ('Dinner recalled',9900000000000000,0,0,1,1,1);
            INSERT INTO chat_message_join VALUES(1,1),(2,2),(3,3),(1,4),(1,5),(1,6);
            """
        try #require(sqlite3_exec(sqlite, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(sqlite)
        let reader = try MacMessages.Reader(url: file)
        #expect(try reader.choices().map(\.id) == ["a","b"])
        #expect(try reader.search("dinner", ids: ["a"]) == ["A — Dinner A", "A — Dinner old"])
        #expect(try reader.search("dinner", ids: nil) == ["A — Dinner A", "B — Dinner B", "A — Dinner old"])
        #expect(try reader.search("", ids: ["b"]) == ["B — Dinner B"])
        #expect(try reader.search("%", ids: nil).isEmpty)
        #expect(throws: MacMessages.Unavailable.self) { try reader.search("dinner", ids: []) }
        #expect(throws: MacMessages.Unavailable.self) { try reader.search("dinner", ids: ["gone"]) }
    }

    @Test func attributedBodyDecodesTypedstreamFixturesAndCorruptData() throws {
        let prefix = typedstreamPrefix
        let short = prefix + lengthPrefix(0x05) + Data("Hello".utf8) + Data([0x86, 0x84])
        #expect(decodeAttributedBody(short) == "Hello")
        #expect(MacMessages.decodeAttributedBody(short) == "Hello")

        let unicode = "Café 👋🏿 naïve"
        let unicodeBytes = Array(unicode.utf8)
        #expect(unicodeBytes.count < 128)
        let unicodeFixture = prefix + [UInt8(unicodeBytes.count)] + Data(unicodeBytes)
        #expect(decodeAttributedBody(unicodeFixture) == unicode)

        let long = String(repeating: "long message ", count: 20)
        let longBytes = Array(long.utf8)
        #expect(longBytes.count >= 128)
        let longFixture = prefix + lengthPrefix(longBytes.count) + Data(longBytes)
        #expect(decodeAttributedBody(longFixture) == long)

        let forced16 = prefix + [0x82] + uint32LE(UInt64(longBytes.count)) + Data(longBytes)
        #expect(decodeAttributedBody(forced16) == long)
        let forced83Four = prefix + [0x83] + uint32LE(UInt64(longBytes.count)) + Data(longBytes)
        #expect(decodeAttributedBody(forced83Four) == long)
        var forced83Eight = prefix + [0x83]
        forced83Eight += uint64LE(UInt64(longBytes.count))
        forced83Eight += Data(longBytes)
        #expect(decodeAttributedBody(forced83Eight) == long)

        #expect(decodeAttributedBody(Data()) == nil)
        #expect(decodeAttributedBody(Data("NSString".utf8)) == nil)
        #expect(decodeAttributedBody(prefix.dropLast()) == nil)
        #expect(decodeAttributedBody(prefix + [0x05] + Data("Hi".utf8)) == nil)
        #expect(decodeAttributedBody(prefix + [0x00] + Data("empty".utf8)) == nil)
        #expect(decodeAttributedBody(prefix + [0x82, 0xff] + Data("short".utf8)) == nil)
        #expect(decodeAttributedBody(prefix + [0x05] + Data([0xff, 0xfe])) == nil)
        #expect(decodeAttributedBody(prefix + [0x81, 0x01] + Data("x".utf8)) == nil)
        #expect(decodeAttributedBody(prefix + [0x81, 0x80, 0x00] + Data(repeating: 0x61, count: 3)) == nil)
    }

    @Test func richQuerySupportsAttributedBodiesFiltersDatesAndLimits() throws {
        let file = try makeRichDatabase()
        defer { try? FileManager.default.removeItem(at: file) }
        let reader = try MacMessages.Reader(url: file)
        let jan15 = try isoDate("2026-01-15T10:00:00Z")
        let jan16 = try isoDate("2026-01-16T10:00:00Z")
        let jan14 = try isoDate("2026-01-14T10:00:00Z")

        func lookup(query: String = "", start: String? = nil, end: String? = nil,
                    limit: Int? = nil, filter: String? = nil) throws -> MacLookup {
            try #require(MacLookup(request: MacToolRequest(source: "messages", query: query,
                                                           start: start, end: end, limit: limit,
                                                           filter: filter, call: UUID()), bot: "test"))
        }

        let recent = try reader.query(try lookup())
        #expect(recent.count == 4)
        #expect(recent[0] == "[\(MacDate.stamp(jan16))] +15551234 (+15559999): Secret attributed plan")
        #expect(recent[1] == "[\(MacDate.stamp(jan15))] Family (alice@example.test): Dinner at 7")
        #expect(recent[2].hasPrefix("[\(MacDate.stamp(jan14))] Family (Me): "))
        #expect(recent[2].contains("Old attributed body"))
        #expect(recent[3].contains("Older dinner"))

        #expect(try reader.query(try lookup(query: "attributed")).count == 2)
        let family = try reader.query(try lookup(query: "Family"))
        #expect(family.count == 3)
        #expect(family.allSatisfy { $0.contains("Family (") })
        #expect(try reader.query(try lookup(query: "secret")).map { $0.contains("Secret attributed plan") } == [true])
        #expect(try reader.query(try lookup(filter: "+1555")).count == 1)
        #expect(try reader.query(try lookup(filter: "family")).count == 3)
        let alice = try reader.query(try lookup(filter: "alice@example.test"))
        #expect(alice.count == 2)

        let narrowed = try reader.query(try lookup(start: "2026-01-15T00:00:00Z", end: "2026-01-15T23:59:59Z"))
        #expect(narrowed.count == 1)
        #expect(narrowed[0].contains("Dinner at 7"))
        #expect(try reader.query(try lookup(start: "2026-01-16T00:00:00Z")).count == 1)
        let onJan14 = try reader.query(try lookup(start: "2026-01-14T00:00:00Z", end: "2026-01-14T23:59:59Z"))
        try #require(onJan14.count == 1)
        #expect(onJan14[0].contains("Old attributed body"))
        #expect(try reader.query(try lookup(limit: 1)).count == 1)
        #expect(try reader.query(try lookup(start: "2026-01-16T00:00:00Z",
                                            end: "2026-01-15T00:00:00Z")).isEmpty)
    }

    @Test func richQueryCapsLargeOutputsAtSixtyKilobytes() throws {
        let file = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var sqlite: OpaquePointer?
        try #require(sqlite3_open(file.path, &sqlite) == SQLITE_OK)
        let schema = """
            CREATE TABLE chat(ROWID INTEGER PRIMARY KEY, guid TEXT, display_name TEXT, chat_identifier TEXT, is_archived INTEGER);
            CREATE TABLE handle(ROWID INTEGER PRIMARY KEY, id TEXT);
            CREATE TABLE message(ROWID INTEGER PRIMARY KEY, handle_id INTEGER, text TEXT, attributedBody BLOB, date INTEGER, item_type INTEGER, associated_message_type INTEGER, date_retracted INTEGER, is_from_me INTEGER, is_sent INTEGER);
            CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER);
            INSERT INTO chat VALUES (1, 'guid', 'Big Chat', 'big', 0);
            INSERT INTO handle VALUES (1, 'sender');
            """
        try #require(sqlite3_exec(sqlite, schema, nil, nil, nil) == SQLITE_OK)
        let body = String(repeating: "x", count: 1000)
        for index in 0..<80 {
            let date = Int64((Date(timeIntervalSince1970: 1_700_000_000 + Double(index)).timeIntervalSinceReferenceDate) * 1_000_000_000)
            let sql = "INSERT INTO message VALUES (\(index + 1), 1, '\(body)', NULL, \(date), 0, 0, 0, 0, 1); INSERT INTO chat_message_join VALUES (1, \(index + 1));"
            try #require(sqlite3_exec(sqlite, sql, nil, nil, nil) == SQLITE_OK)
        }
        sqlite3_close(sqlite)
        let reader = try MacMessages.Reader(url: file)
        let lookup = try #require(MacLookup(request: MacToolRequest(source: "messages", query: "", limit: 100,
                                                                    call: UUID()), bot: "test"))
        let lines = try reader.query(lookup)
        #expect(lines.last == "[Output shortened]")
        #expect(lines.count < 100)
        #expect(lines.joined(separator: "\n").utf8.count <= 60_000)
    }

    // MARK: Fixtures

    private var typedstreamPrefix: Data {
        var data = Data([0x04, 0x0b])
        data += Data("streamtyped".utf8)
        data += Data([0x81, 0xe8, 0x03, 0x84, 0x01, 0x40, 0x84, 0x84, 0x84, 0x12])
        data += Data("NSAttributedString".utf8)
        data += Data([0x00, 0x84, 0x84, 0x08])
        data += Data("NSObject".utf8)
        data += Data([0x00, 0x85, 0x92, 0x84, 0x84, 0x84, 0x08])
        data += Data("NSString".utf8)
        data += Data([0x01, 0x94, 0x84, 0x01, 0x2b])
        return data
    }

    private func lengthPrefix(_ length: Int) -> Data {
        if length < 0x80 { return Data([UInt8(length)]) }
        if length <= Int(UInt16.max) {
            return Data([0x81, UInt8(length & 0xff), UInt8((length >> 8) & 0xff)])
        }
        return Data([0x82]) + uint32LE(UInt64(length))
    }

    private func uint32LE(_ value: UInt64) -> Data {
        Data((0..<4).map { UInt8((value >> (8 * UInt64($0))) & 0xff) })
    }

    private func uint64LE(_ value: UInt64) -> Data {
        Data((0..<8).map { UInt8((value >> (8 * UInt64($0))) & 0xff) })
    }

    private func isoDate(_ value: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: value))
    }

    private func cocoaNanos(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSinceReferenceDate * 1_000_000_000).rounded())
    }

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func makeRichDatabase() throws -> URL {
        let file = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let jan10 = try isoDate("2026-01-10T10:00:00Z")
        let jan14 = try isoDate("2026-01-14T10:00:00Z")
        let jan15 = try isoDate("2026-01-15T10:00:00Z")
        let jan16 = try isoDate("2026-01-16T10:00:00Z")
        let secretFixture = typedstreamPrefix + lengthPrefix(22) + Data("Secret attributed plan".utf8)
        let meFixture = typedstreamPrefix + lengthPrefix(19) + Data("Old attributed body".utf8)
        let schema = """
            CREATE TABLE chat(ROWID INTEGER PRIMARY KEY, guid TEXT, display_name TEXT, chat_identifier TEXT, is_archived INTEGER);
            CREATE TABLE handle(ROWID INTEGER PRIMARY KEY, id TEXT);
            CREATE TABLE message(ROWID INTEGER PRIMARY KEY, handle_id INTEGER, text TEXT, attributedBody BLOB, date INTEGER, item_type INTEGER, associated_message_type INTEGER, date_retracted INTEGER, is_from_me INTEGER, is_sent INTEGER);
            CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER);
            INSERT INTO chat VALUES
              (1, 'g1', 'Family', 'family-id', 0),
              (2, 'g2', NULL, '+15551234', 0),
              (3, 'g3', 'Archived', 'arch', 1);
            INSERT INTO handle VALUES (1, 'alice@example.test'), (2, '+15559999');
            INSERT INTO message VALUES
              (1, 1, 'Dinner at 7', NULL, \(cocoaNanos(jan15)), 0, 0, 0, 0, 1),
              (2, 2, NULL, X'\(hex(secretFixture))', \(cocoaNanos(jan16)), 0, 0, 0, 0, 1),
              (3, NULL, NULL, X'\(hex(meFixture))', \(Int64(jan14.timeIntervalSinceReferenceDate)), 0, 0, 0, 1, 1),
              (4, 1, 'Archived hidden', NULL, \(cocoaNanos(jan16)), 0, 0, 0, 0, 1),
              (5, 1, 'Unsent message', NULL, \(cocoaNanos(jan16)), 0, 0, 0, 1, 0),
              (6, 1, 'Retracted', NULL, \(cocoaNanos(jan16)), 0, 0, 1, 0, 1),
              (7, 1, 'Older dinner', NULL, \(cocoaNanos(jan10)), 0, 0, 0, 0, 1);
            INSERT INTO chat_message_join VALUES (1,1),(2,2),(1,3),(3,4),(1,5),(1,6),(1,7);
            """
        var sqlite: OpaquePointer?
        try #require(sqlite3_open(file.path, &sqlite) == SQLITE_OK)
        let result = sqlite3_exec(sqlite, schema, nil, nil, nil)
        sqlite3_close(sqlite)
        try #require(result == SQLITE_OK)
        return file
    }
}
