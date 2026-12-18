import AppKit
import Foundation
import HermesBotCore
import HermesKit
import Testing
@testable import HermesBot

@MainActor
struct MacLibraryTests {
    private let files = FileManager.default

    private func temporaryFolder() throws -> URL {
        let url = files.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    @Test func snippetsKeepLiteralTermsAndBoundedContext() throws {
        for bad in ["", " ", "line\nbreak", String(repeating: "x", count: 121)] {
            #expect(throws: MacLibraryUnavailable.self) { try Snippets(bad) }
        }
        var matches = try Snippets("a+b")
        try matches.add("aaab", title: "Wrong")
        #expect(matches.results.isEmpty)
        for i in 0...5 {
            try matches.add("A+B" + String(repeating: "x", count: 250), title: "Note \(i)")
        }
        #expect(matches.results.count == 3)
        #expect(matches.results.allSatisfy { $0.contains("A+B") && $0.count < 100 })
    }

    @Test func readsPDFTextAndFallsBackToFilename() async throws {
        let root = try temporaryFolder()
        defer { try? files.removeItem(at: root) }
        let url = root.appending(component: "Flight.pdf")
        var page = CGRect(x: 0, y: 0, width: 320, height: 160)
        let context = try #require(CGContext(url as CFURL, mediaBox: &page, nil))
        context.beginPDFPage(nil)
        context.textPosition = CGPoint(x: 20, y: 80)
        let line = NSAttributedString(string: "Board at Gate 27", attributes: [.font: NSFont.systemFont(ofSize: 14)])
        CTLineDraw(CTLineCreateWithAttributedString(line), context)
        context.endPDFPage()
        context.closePDF()
        var hits = try Snippets("gate")
        try DocumentSpotlight.collect([url.path], matches: &hits)
        #expect(hits.results.first?.contains("Gate 27") == true)
        try Data("not a PDF".utf8).write(to: url)
        var fallback = try Snippets("flight")
        try DocumentSpotlight.collect([url.path], matches: &fallback)
        #expect(fallback.results == ["Flight.pdf"])
    }

    @Test func noteQueriesAndOutputsAreGenerousButBounded() throws {
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        let identity = NoteIdentity(id: "ID-1", folder: "F", account: "A",
                                    created: Date(timeIntervalSince1970: 1_600_000_000))
        let body = String(repeating: "alpha ", count: 80) + "target phrase" + String(repeating: " omega", count: 80)
        let document = NoteDocument(identity: identity, title: "Trip Plan", folder: "Travel",
                                    modified: Date(timeIntervalSince1970: 1_700_000_000), text: body)
        let search = NoteOutput.search([document], phrase: "target", timeZone: utc)
        #expect(search.contains("Trip Plan"))
        #expect(search.contains("Folder: Travel"))
        #expect(search.contains("target phrase"))
        #expect(search.utf8.count < 1500)
        let recent = NoteOutput.recent([document], timeZone: utc)
        #expect(recent.contains("Preview:"))
        #expect(recent.contains("Modified: 2023-11-14"))
        let huge = NoteDocument(identity: identity, title: "Huge", folder: "Travel",
                                modified: document.modified, text: String(repeating: "b", count: 80_000))
        let full = NoteOutput.full([huge], selector: "Huge", timeZone: utc)
        #expect(full.utf8.count <= 60_000)
        #expect(full.contains("...[truncated]"))

        func lookup(query: String = "", filter: String? = nil, action: String? = nil,
                    limit: Int? = nil) throws -> MacLookup {
            try #require(MacLookup(request: MacToolRequest(source: "note", query: query, limit: limit,
                                                           filter: filter, action: action, call: UUID()),
                                   bot: "test"))
        }
        #expect(NoteQuery(try lookup()).mode == .recent)
        #expect(NoteQuery(try lookup(query: "flight")).mode == .search("flight"))
        #expect(NoteQuery(try lookup(filter: "Note-42")).mode == .read("Note-42"))
        #expect(NoteQuery(try lookup(query: "Trip", action: "read")).mode == .read("Trip"))
        #expect(NoteQuery(try lookup(limit: 200)).limit == 100)
    }
}
