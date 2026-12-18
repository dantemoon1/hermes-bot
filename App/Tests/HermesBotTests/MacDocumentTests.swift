import AppKit
import Foundation
import HermesBotCore
import HermesKit
import Testing
@testable import HermesBot

@MainActor
struct MacDocumentTests {
    private let files = FileManager.default

    private func home() throws -> URL {
        let root = files.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        for name in ["Documents", "Desktop", "Downloads", "Pictures"] {
            try files.createDirectory(at: root.appending(component: name), withIntermediateDirectories: true)
        }
        return root
    }

    @Test func spotlightUsesIndexCandidatesOnlyAndKeepsPartialResults() throws {
        let root = try home()
        defer { try? files.removeItem(at: root) }
        let cloud = root.appending(path: "Library/Mobile Documents/com~apple~CloudDocs/Trips")
        try files.createDirectory(at: cloud, withIntermediateDirectories: true)
        let trip = cloud.appending(component: "Plan.md")
        let outside = root.appending(path: "Pictures/Itinerary.txt")
        let binary = root.appending(path: "Pictures/Ticket.pages")
        let malformed = root.appending(path: "Downloads/Broken.md")
        let missing = root.appending(path: "Downloads/Missing.txt")
        try Data("Ferry time".utf8).write(to: trip)
        try Data("Ferry route".utf8).write(to: outside)
        try Data([0, 1, 2]).write(to: binary)
        try Data([0xff]).write(to: malformed)
        try Data("Ferry secret".utf8).write(to: root.appending(path: "Desktop/Unindexed.txt"))
        var matches = try Snippets("ferry")
        try DocumentSpotlight.collect([missing, trip, trip, binary, outside, malformed].map(\.path),
                                      matches: &matches)
        #expect(matches.results == ["Plan.md — Ferry time", "Ticket.pages", "Itinerary.txt — Ferry route"])
        var filenames = try Snippets("broken")
        try DocumentSpotlight.collect([malformed.path], matches: &filenames)
        #expect(filenames.results == ["Broken.md"])
    }

    @Test func spotlightSearchesAcrossFoldersAndQuotesQueryData() throws {
        let root = try home()
        defer { try? files.removeItem(at: root) }
        let neighbor = URL(fileURLWithPath: root.path + "-other", isDirectory: true)
        try files.createDirectory(at: neighbor, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: neighbor) }
        let file = neighbor.appending(component: "Private.txt")
        try Data("secret".utf8).write(to: file)
        let link = root.appending(component: "link")
        try files.createSymbolicLink(at: link, withDestinationURL: neighbor)
        var links = try Snippets("secret")
        try DocumentSpotlight.collect([link.appending(component: "Private.txt").path], matches: &links)
        #expect(links.results.isEmpty)
        var matches = try Snippets("secret")
        try DocumentSpotlight.collect([file.path], matches: &matches)
        #expect(matches.results == ["Private.txt — secret"])
        let expression = DocumentSpotlight.expression(#"a"*?\b"#)
        #expect(expression == #"(kMDItemFSName == "*a\"\*\?\\b*"cd || kMDItemTextContent == "*a\"\*\?\\b*"cd)"#)
    }

    @Test func personalNotesChecksAncestryAcrossAccountsAndSkipsBadCandidates() throws {
        let notes = FictionalNotes()
        notes.folders["C"] = "new"
        notes.members["A"] = ["gone", "locked", "shared", "trash", "translated", "shared-tree", "moved", "one"]
        notes.members["C"] = ["three"] + (0..<800).map { "later-\($0)" }
        notes.parents = ["one": "Summer", "trash": "Recently Deleted", "translated": "最近削除した項目",
                         "shared-tree": "Shared", "moved": "Trips"]
        notes.changeOnRead = "moved"
        notes.filteredUnsupported = ["B"]
        #expect(try notes.search() == ["shared — ferry at noon", "one — ferry at noon", "two — ferry at noon"])
        #expect(notes.reads == ["shared", "moved", "one", "two"])
        #expect(Set(notes.titles) == Set(notes.reads))
        #expect(notes.objects.contains(.accountNotes("A", phrase: "ferry")))
        #expect(notes.objects.contains(.accountNotes("B", phrase: nil)))
        #expect(!notes.objects.contains(.note("later-0")))
    }

    @Test func personalNotesUsesTypedSearchTermsAndRejectsUnknownProtection() throws {
        let query = #"hello" or shared is true"#
        let descriptor = try NoteCatalog.Object.accountNotes("A", phrase: query).reference([])
        let specifier = try #require(descriptor.coerce(toDescriptorType: DescType(typeAERecord)))
        #expect(specifier.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue == OSType(formTest))
        let test = try #require(specifier.forKeyword(AEKeyword(keyAEKeyData))?.coerce(toDescriptorType: DescType(typeAERecord)))
        #expect(test.forKeyword(AEKeyword(keyAELogicalOperator))?.enumCodeValue == OSType(kAEAND))
        let terms = try #require(test.forKeyword(AEKeyword(keyAELogicalTerms)))
        #expect(terms.numberOfItems == 2)
        let contains = try #require(terms.atIndex(2)?.coerce(toDescriptorType: DescType(typeAERecord)))
        #expect(contains.forKeyword(AEKeyword(keyAECompOperator))?.enumCodeValue == OSType(kAEContains))
        #expect(contains.forKeyword(AEKeyword(keyAEObject2))?.stringValue == query)
        let notes = FictionalNotes()
        notes.unknownPassword = true
        #expect(try notes.search().isEmpty)
        #expect(notes.reads.isEmpty && notes.titles.isEmpty)
    }

    @Test func noteCatalogListsRecentSearchesAndReadsNotes() throws {
        let notes = FictionalNotes()
        notes.folders = ["A": "first"]
        notes.members = ["A": ["old", "new", "titleonly", "locked", "trash", "shared", "long"]]
        notes.parents = ["trash": "Recently Deleted"]
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        notes.modifiedDates = ["old": base, "new": base + 100, "titleonly": base + 200,
                               "shared": base + 50, "long": base + 300, "locked": base + 400,
                               "trash": base + 500]
        notes.createdDates = ["new": base - 1000]
        notes.noteTitles = ["old": "Old Plan", "new": "Launch Plan", "titleonly": "Launch Check",
                            "shared": "Shared Plan", "long": "Long Note", "locked": "Locked",
                            "trash": "Deleted"]
        notes.bodies = ["old": "nothing", "new": "the launch is tomorrow",
                        "titleonly": "no keyword here", "shared": "shared body",
                        "long": String(repeating: "word ", count: 12_000),
                        "locked": "secret", "trash": "deleted"]
        let catalog = notes.catalog
        let recent = try catalog.recentNotes(limit: 3)
        #expect(recent.map(\.title) == ["Long Note", "Launch Check", "Launch Plan"])
        #expect(recent.allSatisfy { $0.folder == "Personal" })
        let search = try catalog.search(phrase: "Launch", limit: 10)
        #expect(search.map(\.title) == ["Launch Check", "Launch Plan"])
        #expect(try catalog.search(phrase: "Launch", limit: 1).count == 1)
        let byID = try catalog.readNotes(selector: "new", limit: 10)
        #expect(byID.map(\.identity.id) == ["new"])
        #expect(byID.first?.text == "the launch is tomorrow")
        let byTitle = try catalog.readNotes(selector: "Launch Plan", limit: 10)
        #expect(byTitle.map(\.title) == ["Launch Plan"])
        #expect(try catalog.readNotes(selector: "locked", limit: 10).isEmpty)
        #expect(try catalog.readNotes(selector: "Deleted", limit: 10).isEmpty)
        #expect(try catalog.readNotes(selector: "Shared Plan", limit: 10).map(\.title) == ["Shared Plan"])
        let full = NoteOutput.full(try catalog.readNotes(selector: "Long Note", limit: 1))
        #expect(full.utf8.count <= 60_000)
        #expect(full.contains("...[truncated]"))
        #expect(full.contains("Folder: Personal"))
    }

    @Test func noteOutputAndQueryModesAreBounded() throws {
        let identity = NoteIdentity(id: "N1", folder: "F", account: "A",
                                    created: Date(timeIntervalSince1970: 1_600_000_000))
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        let body = String(repeating: "before ", count: 50) + "secret phrase" + String(repeating: " after", count: 50)
        let document = NoteDocument(identity: identity, title: "Recipe", folder: "Cooking",
                                    modified: modified, text: body)
        let recent = NoteOutput.recent([document])
        #expect(recent.contains("Recipe"))
        #expect(recent.contains("Folder: Cooking"))
        #expect(recent.contains("Modified:"))
        #expect(recent.contains("Preview:"))
        let search = NoteOutput.search([document], phrase: "secret")
        #expect(search.contains("secret phrase"))
        #expect(search.utf8.count < 2000)
        let long = NoteDocument(identity: identity, title: "Long", folder: "Cooking",
                                modified: modified, text: String(repeating: "a", count: 60_000))
        let full = NoteOutput.full([long], selector: "Long")
        #expect(full.utf8.count <= 60_000)
        #expect(full.contains("Folder: Cooking"))
        #expect(full.contains("Created:"))
        #expect(full.contains("...[truncated]"))
        #expect(NoteOutput.full([], selector: "Missing").contains("No note found"))

        func lookup(query: String = "", filter: String? = nil, action: String? = nil,
                    limit: Int? = nil) throws -> MacLookup {
            try #require(MacLookup(request: MacToolRequest(source: "notes", query: query, limit: limit,
                                                           filter: filter, action: action, call: UUID()),
                                   bot: "test"))
        }
        #expect(NoteQuery(try lookup()).mode == .recent)
        #expect(NoteQuery(try lookup()).limit == 25)
        #expect(NoteQuery(try lookup(query: "Trip")).mode == .search("Trip"))
        #expect(NoteQuery(try lookup(filter: "Note ID")).mode == .read("Note ID"))
        #expect(NoteQuery(try lookup(query: "Trip", action: "read")).mode == .read("Trip"))
        #expect(NoteQuery(try lookup(query: "Trip", filter: "ID", action: "read")).mode == .read("ID"))
        #expect(NoteQuery(try lookup(limit: 200)).limit == 100)
        #expect(NoteQuery(try lookup(limit: 1)).limit == 1)
    }

    @Test func directFilesReadListGrepAndBudget() async throws {
        let root = files.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let text = root.appending(component: "notes.txt")
        try Data("alpha\nbeta match\ngamma\n".utf8).write(to: text)
        let binary = root.appending(component: "binary.png")
        try Data([0, 1, 2]).write(to: binary)
        let sub = root.appending(component: "Folder", directoryHint: .isDirectory)
        try files.createDirectory(at: sub, withIntermediateDirectories: true)

        let readLookup = try #require(MacLookup(request: MacToolRequest(source: "files", query: "",
                                                                        filter: text.path, call: UUID()), bot: "test"))
        let content = try await MacLibrary.files(readLookup)
        #expect(content.contains("alpha"))
        #expect(content.contains("beta match"))
        #expect(content.contains("Size:"))
        #expect(content.contains("Modified:"))

        let grepLookup = try #require(MacLookup(request: MacToolRequest(source: "files", query: "match",
                                                                       filter: text.path, call: UUID()), bot: "test"))
        let grep = try await MacLibrary.files(grepLookup)
        #expect(grep.contains("2:"))
        #expect(grep.contains("beta match"))

        let listLookup = try #require(MacLookup(request: MacToolRequest(source: "files", query: "",
                                                                       filter: root.path, call: UUID()), bot: "test"))
        let listing = try await MacLibrary.files(listLookup)
        #expect(listing.contains("Directory:"))
        #expect(listing.contains("[dir] Folder"))
        #expect(listing.contains("[file] notes.txt"))
        #expect(listing.contains("[file] binary.png"))

        let filterLookup = try #require(MacLookup(request: MacToolRequest(source: "files", query: "note",
                                                                         filter: root.path, call: UUID()), bot: "test"))
        let filteredListing = try await MacLibrary.files(filterLookup)
        #expect(filteredListing.contains("notes.txt"))
        #expect(!filteredListing.contains("binary.png"))

        let missingLookup = try #require(MacLookup(request: MacToolRequest(source: "files", query: "",
                                                                          filter: root.appending(component: "missing").path,
                                                                          call: UUID()), bot: "test"))
        #expect(try await MacLibrary.files(missingLookup).contains("Path not found"))

        let binaryLookup = try #require(MacLookup(request: MacToolRequest(source: "files", query: "",
                                                                          filter: binary.path, call: UUID()), bot: "test"))
        #expect(try await MacLibrary.files(binaryLookup).contains("Unsupported or binary file"))

        let big = root.appending(component: "big.log")
        try Data(String(repeating: "z", count: 70_000).utf8).write(to: big)
        let bigLookup = try #require(MacLookup(request: MacToolRequest(source: "files", query: "",
                                                                      filter: big.path, call: UUID()), bot: "test"))
        let bigOutput = try await MacLibrary.files(bigLookup)
        #expect(bigOutput.utf8.count <= 60_000)
        #expect(bigOutput.contains("...[truncated]"))
    }

    @Test func directPDFReadingAndLineSearch() async throws {
        let root = files.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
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
        let readLookup = try #require(MacLookup(request: MacToolRequest(source: "files", query: "",
                                                                        filter: url.path, call: UUID()), bot: "test"))
        #expect(try await MacLibrary.files(readLookup).contains("Gate 27"))
        let grepLookup = try #require(MacLookup(request: MacToolRequest(source: "files", query: "gate",
                                                                       filter: url.path, call: UUID()), bot: "test"))
        let grep = try await MacLibrary.files(grepLookup)
        #expect(grep.contains("1:"))
        #expect(grep.contains("Gate 27"))
    }

    @Test func spotlightCollectorReturnsFullPathsMetadataAndExcerpts() throws {
        let root = try home()
        defer { try? files.removeItem(at: root) }
        let trip = root.appending(path: "Documents/Trip.md")
        let code = root.appending(path: "Desktop/Notes.swift")
        let malformed = root.appending(path: "Downloads/Broken.md")
        let binary = root.appending(path: "Downloads/Image.png")
        let missing = root.appending(path: "Downloads/Missing.txt")
        let content = String(repeating: "Rose ", count: 60) + "ferry at noon" + String(repeating: " bay", count: 80)
        try Data(content.utf8).write(to: trip)
        try Data("let ferry = 1\n".utf8).write(to: code)
        try Data([0xff]).write(to: malformed)
        try Data([0, 1, 2]).write(to: binary)
        let neighbor = URL(fileURLWithPath: root.path + "-other", isDirectory: true)
        try files.createDirectory(at: neighbor, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: neighbor) }
        let link = root.appending(path: "Desktop/link")
        try files.createSymbolicLink(at: link, withDestinationURL: neighbor)

        let results = try DocumentLookup.collectMatches(
            paths: [missing.path, trip.path, trip.path, binary.path, malformed.path, code.path, link.path],
            phrase: "ferry", limit: 10)
        #expect(results.map(\.path) == [trip.path, binary.path, malformed.path, code.path])
        let tripResult = try #require(results.first)
        #expect(tripResult.path == trip.path)
        #expect(tripResult.size == Int64(content.utf8.count))
        #expect(tripResult.excerpt?.contains("ferry at noon") == true)
        #expect((tripResult.excerpt?.count ?? 0) <= 420)
        #expect(results[1].excerpt == nil)
        #expect(results[3].excerpt?.contains("ferry") == true)
        #expect(try DocumentLookup.collectMatches(paths: [trip.path, code.path], phrase: "ferry", limit: 1).count == 1)

        let formatted = DocumentLookup.formatMatches(results, phrase: "ferry", limit: 10)
        #expect(formatted.contains(trip.path))
        #expect(formatted.contains("Modified:"))
        #expect(formatted.contains("ferry at noon"))
        #expect(DocumentLookup.formatMatches([], phrase: "ferry", limit: 10).contains("No files found"))

        let newest = Date(timeIntervalSince1970: 1_700_000_300)
        let older = Date(timeIntervalSince1970: 1_700_000_100)
        let oldest = Date(timeIntervalSince1970: 1_700_000_000)
        try files.setAttributes([.modificationDate: newest], ofItemAtPath: trip.path)
        try files.setAttributes([.modificationDate: older], ofItemAtPath: code.path)
        try files.setAttributes([.modificationDate: oldest], ofItemAtPath: malformed.path)
        try files.setAttributes([.modificationDate: oldest], ofItemAtPath: binary.path)
        try Data("hidden".utf8).write(to: root.appending(path: "Desktop/.hidden"))
        let recent = DocumentLookup.recentFiles(home: root, limit: 1)
        #expect(recent.contains(trip.path))
        #expect(!recent.contains(code.path))
        #expect(!recent.contains(".hidden"))
        let twoRecent = DocumentLookup.recentFiles(home: root, limit: 2)
        #expect(twoRecent.contains(trip.path))
        #expect(twoRecent.contains(code.path))
    }

    @Test func directPathBlocksSensitiveCredentialFilesAndSymlinks() throws {
        let root = try home()
        defer { try? files.removeItem(at: root) }
        let envFile = root.appending(path: "Documents/.env")
        let keyFile = root.appending(path: "Documents/server.pem")
        let link = root.appending(path: "Documents/innocent.txt")
        try Data("SECRET=123".utf8).write(to: envFile)
        try Data("PRIVATE KEY".utf8).write(to: keyFile)
        try files.createSymbolicLink(at: link, withDestinationURL: envFile)

        for path in [envFile.path, keyFile.path, link.path, "~/.ssh/id_ed25519", "~/.aws/credentials"] {
            let output = try DocumentLookup.directPath(path, words: "", limit: 10)
            #expect(output.contains("Refused to read sensitive credential path"))
            #expect(!output.contains("SECRET=123") && !output.contains("PRIVATE KEY"))
        }
    }
}

private final class FictionalNotes {
    var folders = ["A": "first", "B": "second", "S": "shared-folder"]
    var members = ["A": ["one", "locked", "shared"], "B": ["two"], "S": ["confidential"]]
    var reads: [String] = []
    var titles: [String] = []
    var objects: [NoteCatalog.Object] = []
    var unknownPassword = false
    var wrongContainer = false
    var addDuringRead = false
    var parents = [String: String]()
    var changeOnRead: String?
    var filteredUnsupported = Set<String>()
    var createdDates = [String: Date]()
    var modifiedDates = [String: Date]()
    var noteTitles = [String: String]()
    var bodies = [String: String]()
    var folderNames = [String: String]()

    var catalog: NoteCatalog { NoteCatalog(get: reply) }

    func search() throws -> [String] {
        var matches = try Snippets("ferry")
        try catalog.searchPersonalNotes(&matches)
        return matches.results
    }

    private func list(_ values: [String]) -> NSAppleEventDescriptor {
        let result = NSAppleEventDescriptor.list()
        for (index, value) in values.enumerated() { result.insert(.init(string: value), at: index + 1) }
        return result
    }

    private func reply(_ object: NoteCatalog.Object, _ path: [NoteReader.Property]) -> NSAppleEventDescriptor {
        objects.append(object)
        switch object {
        case .accounts:
            return path == [.id] ? list(Array(folders.keys)) : .null()
        case .account: return .null()
        case let .accountNotes(account, phrase):
            guard path == [.id], phrase == nil || !filteredUnsupported.contains(account) else { return .null() }
            return list(members[account] ?? [])
        case let .note(id):
            guard id != "gone", let account = members.first(where: { $0.value.contains(id) })?.key,
                  let folder = folders[account] else { return .null() }
            switch path {
            case [.id]: return .init(string: id)
            case [.container, .id]:
                return .init(string: wrongContainer ? "other" : folder)
            case [.container, .name]: return .init(string: folderNames[id] ?? "Personal")
            case [.container, .container, .id]: return .init(string: parents[id] == nil ? account : "parent")
            case [.container, .container, .name]: return .init(string: parents[id] ?? "")
            case [.container, .container, .shared]: return .init(boolean: parents[id] == "Shared")
            case [.container, .container, .container, .id]: return .init(string: account)
            case [.container, .shared]: return .init(boolean: account == "S")
            case [.shared]: return .init(boolean: id == "shared")
            case [.password]: return unknownPassword ? .null() : .init(boolean: id == "locked")
            case [.created]: return .init(date: createdDates[id] ?? Date(timeIntervalSince1970: 1_600_000_000))
            case [.modified]: return .init(date: modifiedDates[id] ?? Date(timeIntervalSince1970: 1_600_000_000))
            case [.name]:
                titles.append(id)
                return .init(string: noteTitles[id] ?? id)
            case [.plaintext]:
                reads.append(id)
                if changeOnRead == id { parents[id] = "Recently Deleted" }
                if addDuringRead { members[account]?.append("added") }
                return .init(string: bodies[id] ?? "ferry at noon")
            default: return .null()
            }
        }
    }
}
