import AppKit
import Foundation
import HermesBotCore
import HermesKit

enum MacLibrary {
    static func notes(_ words: String) async throws -> [String] {
        guard Bundle.main.object(forInfoDictionaryKey: "NSAppleEventsUsageDescription") != nil else {
            throw MacLibraryUnavailable()
        }
        let notes = try await NotesProcess.running()
        var matches = try Snippets(words)
        try notes.catalog().searchPersonalNotes(&matches)
        return matches.results
    }

    static func files(_ words: String) async throws -> [String] {
        var matches = try Snippets(words)
        try DocumentSpotlight.search(&matches)
        return matches.results
    }

    static func notes(_ lookup: MacLookup) async throws -> String {
        guard Bundle.main.object(forInfoDictionaryKey: "NSAppleEventsUsageDescription") != nil else {
            throw MacLibraryUnavailable()
        }
        let notes = try await NotesProcess.running()
        let catalog = notes.catalog()
        let query = NoteQuery(lookup)
        switch query.mode {
        case .recent:
            let documents = try catalog.recentNotes(limit: query.limit)
            return NoteOutput.recent(documents)
        case let .search(phrase):
            let documents = try catalog.search(phrase: phrase, limit: query.limit)
            return NoteOutput.search(documents, phrase: phrase)
        case let .read(selector):
            guard !selector.isEmpty else { return "Specify a note title or ID to read." }
            let documents = try catalog.readNotes(selector: selector, limit: query.limit)
            return NoteOutput.full(documents, selector: selector)
        }
    }
}

struct MacLibraryUnavailable: Error {}

struct Snippets {
    let phrase: String
    private(set) var results = [String]()

    init(_ words: String) throws {
        guard words.utf8.count <= 512 else { throw MacLibraryUnavailable() }
        phrase = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty, phrase.count <= 120,
              words.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { throw MacLibraryUnavailable() }
    }

    var full: Bool { results.count >= 3 }

    mutating func appendResult(_ line: String) {
        guard !full, !results.contains(line), line.count <= 300, line.utf8.count <= 1200 else { return }
        results.append(line)
    }

    mutating func add(_ text: String, title: String) throws {
        guard !text.utf8.contains(0) else { throw MacLibraryUnavailable() }
        var start = text.startIndex
        while !full,
              let hit = text.range(of: phrase, options: [.caseInsensitive, .literal], range: start..<text.endIndex) {
            let left = text.index(hit.lowerBound, offsetBy: -48, limitedBy: start) ?? start
            let right = text.index(hit.upperBound, offsetBy: 48, limitedBy: text.endIndex) ?? text.endIndex
            let excerpt = text[left..<right].split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let snippet = "\(title.prefix(72)) — \(excerpt)"
            guard snippet.count <= 300, snippet.utf8.count <= 1200 else { throw MacLibraryUnavailable() }
            results.append(snippet)
            start = right
        }
    }
}

// MARK: - Note lookup and output

struct NoteQuery: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case recent
        case search(String)
        case read(String)
    }

    let mode: Mode
    let limit: Int

    init(_ lookup: MacLookup) {
        let words = lookup.words.trimmingCharacters(in: .whitespacesAndNewlines)
        let filter = lookup.filter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let action = lookup.action?.lowercased()
        let requested = MacOutput.limit(lookup.limit, defaultValue: 25, maximum: 100)
        if action == "read" {
            mode = .read(filter.isEmpty ? words : filter)
        } else if !filter.isEmpty {
            mode = .read(filter)
        } else if !words.isEmpty {
            mode = .search(words)
        } else {
            mode = .recent
        }
        limit = requested
    }
}

struct NoteDocument: Equatable, Sendable {
    let identity: NoteIdentity
    let title: String
    let folder: String
    let modified: Date
    let text: String
}

enum NoteOutput {
    static func recent(_ documents: [NoteDocument], timeZone: TimeZone = .current) -> String {
        guard !documents.isEmpty else { return "No notes found." }
        var blocks = ["Recent notes (\(documents.count))"]
        for document in documents {
            let title = MacOutput.flatten(document.title.isEmpty ? "Untitled" : document.title)
            let folder = MacOutput.flatten(document.folder.isEmpty ? "Notes" : document.folder)
            let preview = document.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "(empty note)"
                : MacOutput.excerpt(document.text, maxChars: 200)
            blocks.append("""
                \(title)
                  Folder: \(folder) · Modified: \(MacDate.stamp(document.modified, timeZone: timeZone))
                  ID: \(document.identity.id)
                  Preview: \(preview)
                """)
        }
        return MacOutput.join(blocks)
    }

    static func search(_ documents: [NoteDocument], phrase: String,
                       timeZone: TimeZone = .current) -> String {
        guard !documents.isEmpty else { return "No notes found matching \"\(MacOutput.flatten(phrase))\"." }
        var blocks = ["Notes matching \"\(MacOutput.flatten(phrase))\" (\(documents.count))"]
        for document in documents {
            let title = MacOutput.flatten(document.title.isEmpty ? "Untitled" : document.title)
            let folder = MacOutput.flatten(document.folder.isEmpty ? "Notes" : document.folder)
            let excerpt = MacOutput.excerptAround(document.text, phrase: phrase, radius: 150)
            let body = excerpt.isEmpty ? "(empty note)" : excerpt
            blocks.append("""
                \(title)
                  Folder: \(folder) · Modified: \(MacDate.stamp(document.modified, timeZone: timeZone))
                  ID: \(document.identity.id)
                  \(body)
                """)
        }
        return MacOutput.join(blocks)
    }

    static func full(_ documents: [NoteDocument], selector: String = "",
                     timeZone: TimeZone = .current) -> String {
        guard !documents.isEmpty else { return "No note found matching \"\(MacOutput.flatten(selector))\"." }
        var blocks: [String] = []
        for document in documents {
            let title = MacOutput.flatten(document.title.isEmpty ? "Untitled" : document.title)
            let folder = MacOutput.flatten(document.folder.isEmpty ? "Notes" : document.folder)
            let created = MacDate.stamp(document.identity.created, timeZone: timeZone)
            let modified = MacDate.stamp(document.modified, timeZone: timeZone)
            let header = """
                \(title)
                  Folder: \(folder) · Created: \(created) · Modified: \(modified)
                  ID: \(document.identity.id)
                """
            let text = document.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = text.isEmpty ? "(empty note)" : MacOutput.clip(text, maxBytes: 50_000,
                                                                      suffix: "\n...[truncated]")
            blocks.append(header + "\n\n" + body)
        }
        return MacOutput.join(blocks)
    }
}

// MARK: - Private Apple Notes

struct NoteIdentity: Codable, Equatable, Sendable {
    let id: String
    let folder: String
    let account: String
    let created: Date
}

/// A small read-only vocabulary from Notes.sdef. Tests supply descriptors without
/// looking for a running application or sending Apple events.
struct NoteReader {
    enum Property: UInt32 {
        case id = 0x49442020              // ID
        case container = 0x636e7472       // cntr
        case shared = 0x73687264          // shrd
        case password = 0x70777072        // pwpr
        case created = 0x61736364         // ascd
        case modified = 0x61736d6f        // asmo
        case name = 0x706e616d           // pnam
        case plaintext = 0x74657874      // text
    }

    struct Snapshot: Equatable {
        let identity: NoteIdentity
        let modified: Date
        let title: String
        let folderName: String
    }

    let get: ([Property]) throws -> NSAppleEventDescriptor

    fileprivate func eligible(id: String, personalAccount: String) throws -> Snapshot? {
        guard try get([.id]).checkedText(limit: 512) == id else { throw MacLibraryUnavailable() }
        if try get([.password]).checkedFlag() { return nil }
        let folder = try get([.container, .id]).checkedText(limit: 512)
        guard try personalFolder(in: personalAccount) else { return nil }
        guard let created = try get([.created]).checkedDate,
              let modified = try get([.modified]).checkedDate else { throw MacLibraryUnavailable() }
        let folderName = try get([.container, .name]).checkedName()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = NoteIdentity(id: id, folder: folder, account: personalAccount, created: created)
        let title = try get([.name]).checkedName()
        return Snapshot(identity: identity, modified: modified, title: title, folderName: folderName)
    }

    private func personalFolder(in account: String) throws -> Bool {
        var path: [Property] = [.container]
        for _ in 0..<16 {
            guard try !get(path + [.shared]).checkedFlag() else { return false }
            let name = try get(path + [.name]).checkedName().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !Self.deletedNames.contains(name.lowercased()) else { return false }
            path.append(.container)
            if try get(path + [.id]).checkedText(limit: 512) == account { return true }
        }
        return false
    }

    // Notes.sdef exposes no deleted flag. Match the localized system folder
    // names even when Notes runs in a different language from Hermie.
    private static let deletedNames = Set([
        "Recently Deleted", "Trash", "Deleted", "Deleted Items", "Bin", "Recently Removed",
        "נמחקו לאחרונה", "최근 삭제된 항목", "Baru Dihapus", "Äskettäin poistetut", "Recent verwijderd",
        "Недавно удаленные", "Недавно удалённые", "Nemrég törölt", "Son Silinenler", "Eliminate",
        "Eliminadas", "Πρόσφατες διαγραφές", "Eliminades fa poc", "Suppr. récentes", "Suppressions récentes",
        "最近刪除", "المحذوفة مؤخرًا", "Senast raderade", "Nylig slettet", "Ostatnio usunięte",
        "हालिया डिलीट किए गए", "Slettet for nylig", "ที่ลบล่าสุด", "最近删除", "Terbaru Dipadam",
        "Nedávno vymazané", "Nedávno smazané", "Nedavno izbrisano", "Zuletzt gelöscht",
        "Đã xóa gần đây", "Recién eliminado", "Недавно видалені", "Șterse recent", "Apagadas",
        "Nedavno obrisano", "最近削除した項目"
    ].map { $0.lowercased() })

    fileprivate func read(_ before: Snapshot, personalAccount: String) throws -> String {
        let text = try get([.plaintext]).checkedText(limit: 512 * 1024)
        guard try eligible(id: before.identity.id, personalAccount: personalAccount) == before
        else { throw MacLibraryUnavailable() }
        return text
    }
}

private extension NSAppleEventDescriptor {
    func checkedFlag() throws -> Bool {
        if descriptorType == typeFalse || (descriptorType == typeBoolean && data == Data([0])) { return false }
        if descriptorType == typeTrue || (descriptorType == typeBoolean && data == Data([1])) { return true }
        throw MacLibraryUnavailable()
    }

    var checkedDate: Date? { descriptorType == typeLongDateTime ? dateValue : nil }

    func checkedName() throws -> String {
        let name = try checkedText(limit: 512)
        guard name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { throw MacLibraryUnavailable() }
        return name
    }

    func checkedIDs(limit: Int) throws -> [String] {
        guard descriptorType == typeAEList, numberOfItems <= limit else { throw MacLibraryUnavailable() }
        var ids = Set<String>()
        for i in 0..<numberOfItems {
            guard let id = try atIndex(i + 1)?.checkedText(limit: 512),
                  ids.insert(id).inserted else { throw MacLibraryUnavailable() }
        }
        return ids.sorted()
    }

    func checkedText(limit: Int) throws -> String {
        guard descriptorType == typeUnicodeText || descriptorType == typeUTF8Text || descriptorType == typeChar,
              let text = stringValue, !text.isEmpty, text.utf8.count <= limit, !text.utf8.contains(0) else {
            throw MacLibraryUnavailable()
        }
        return text
    }
}

/// Ask for candidate IDs only. Titles and text are read one note at a time
/// after checking its flags and scope. Never request attachments.
struct NoteCatalog {
    enum Object: Equatable {
        case accounts
        case account(String)
        case accountNotes(String, phrase: String?)
        case note(String)
    }

    let get: (Object, [NoteReader.Property]) throws -> NSAppleEventDescriptor

    func reader(_ id: String) -> NoteReader {
        NoteReader { path in try get(.note(id), path) }
    }

    private struct Candidate {
        let account: String
        let id: String
    }

    private struct SnapshotCandidate {
        let account: String
        let snapshot: NoteReader.Snapshot
    }

    private func candidates(deadline: ContinuousClock.Instant, phrase: String? = nil) throws -> ([Candidate], Bool) {
        let accounts = try get(.accounts, [.id]).checkedIDs(limit: 64)
        var result: [Candidate] = []
        var available = false
        for account in accounts {
            try Task.checkCancellation()
            guard .now < deadline else { break }
            let filtered = phrase.flatMap { try? get(.accountNotes(account, phrase: $0), [.id]) }
            let candidates: NSAppleEventDescriptor?
            if let filtered, filtered.descriptorType == typeAEList {
                candidates = filtered
            } else {
                candidates = try? get(.accountNotes(account, phrase: nil), [.id])
            }
            guard let candidates, candidates.descriptorType == typeAEList else { continue }
            available = true
            for index in 0..<min(candidates.numberOfItems, 512) {
                try Task.checkCancellation()
                guard .now < deadline else { break }
                guard let id = try? candidates.atIndex(index + 1)?.checkedText(limit: 512) else { continue }
                result.append(Candidate(account: account, id: id))
            }
        }
        return (result, available)
    }

    private func document(for candidate: SnapshotCandidate) -> NoteDocument? {
        let reader = self.reader(candidate.snapshot.identity.id)
        guard let text = try? reader.read(candidate.snapshot, personalAccount: candidate.account) else {
            return nil
        }
        return NoteDocument(identity: candidate.snapshot.identity,
                            title: candidate.snapshot.title,
                            folder: candidate.snapshot.folderName,
                            modified: candidate.snapshot.modified,
                            text: text)
    }

    func recentNotes(limit: Int) throws -> [NoteDocument] {
        let deadline = ContinuousClock.now + .seconds(15)
        let (list, available) = try candidates(deadline: deadline)
        try Task.checkCancellation()
        guard available else { throw MacLibraryUnavailable() }
        var snapshots: [SnapshotCandidate] = []
        for candidate in list {
            try Task.checkCancellation()
            guard .now < deadline else { break }
            let note = reader(candidate.id)
            guard let snapshot = try? note.eligible(id: candidate.id, personalAccount: candidate.account) else {
                continue
            }
            snapshots.append(SnapshotCandidate(account: candidate.account, snapshot: snapshot))
        }
        snapshots.sort { lhs, rhs in
            if lhs.snapshot.modified != rhs.snapshot.modified {
                return lhs.snapshot.modified > rhs.snapshot.modified
            }
            return lhs.snapshot.title.localizedCaseInsensitiveCompare(rhs.snapshot.title) == .orderedAscending
        }
        var documents: [NoteDocument] = []
        for snapshot in snapshots {
            try Task.checkCancellation()
            guard documents.count < limit, .now < deadline else { break }
            if let document = document(for: snapshot) { documents.append(document) }
        }
        return documents
    }

    func search(phrase: String, limit: Int) throws -> [NoteDocument] {
        let deadline = ContinuousClock.now + .seconds(15)
        let (list, available) = try candidates(deadline: deadline, phrase: phrase)
        try Task.checkCancellation()
        guard available else { throw MacLibraryUnavailable() }
        var documents: [NoteDocument] = []
        for candidate in list {
            try Task.checkCancellation()
            guard .now < deadline else { break }
            let note = reader(candidate.id)
            guard let snapshot = try? note.eligible(id: candidate.id, personalAccount: candidate.account) else {
                continue
            }
            guard let text = try? note.read(snapshot, personalAccount: candidate.account) else { continue }
            guard MacOutput.matches(snapshot.title, phrase) || MacOutput.matches(text, phrase) else { continue }
            documents.append(NoteDocument(identity: snapshot.identity,
                                          title: snapshot.title,
                                          folder: snapshot.folderName,
                                          modified: snapshot.modified,
                                          text: text))
        }
        documents.sort { lhs, rhs in
            if lhs.modified != rhs.modified { return lhs.modified > rhs.modified }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
        return Array(documents.prefix(limit))
    }

    func readNotes(selector: String, limit: Int) throws -> [NoteDocument] {
        let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let deadline = ContinuousClock.now + .seconds(8)
        let (list, available) = try candidates(deadline: deadline)
        try Task.checkCancellation()
        guard available else { throw MacLibraryUnavailable() }
        var documents: [NoteDocument] = []
        for candidate in list {
            try Task.checkCancellation()
            guard .now < deadline else { break }
            let note = reader(candidate.id)
            guard let snapshot = try? note.eligible(id: candidate.id, personalAccount: candidate.account) else {
                continue
            }
            let idMatch = snapshot.identity.id == trimmed ||
                snapshot.identity.id.caseInsensitiveCompare(trimmed) == .orderedSame
            guard idMatch || MacOutput.matches(snapshot.title, trimmed) else { continue }
            guard let text = try? note.read(snapshot, personalAccount: candidate.account) else { continue }
            documents.append(NoteDocument(identity: snapshot.identity,
                                          title: snapshot.title,
                                          folder: snapshot.folderName,
                                          modified: snapshot.modified,
                                          text: text))
        }
        documents.sort { lhs, rhs in
            let leftID = lhs.identity.id.caseInsensitiveCompare(trimmed) == .orderedSame
            let rightID = rhs.identity.id.caseInsensitiveCompare(trimmed) == .orderedSame
            if leftID != rightID { return leftID }
            let leftTitle = lhs.title.caseInsensitiveCompare(trimmed) == .orderedSame
            let rightTitle = rhs.title.caseInsensitiveCompare(trimmed) == .orderedSame
            if leftTitle != rightTitle { return leftTitle }
            if lhs.modified != rhs.modified { return lhs.modified > rhs.modified }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
        return Array(documents.prefix(limit))
    }

    func searchPersonalNotes(_ matches: inout Snippets) throws {
        let accounts = try get(.accounts, [.id]).checkedIDs(limit: 64)
        var available = false
        var bytes = 16 * 1024 * 1024
        let deadline = ContinuousClock.now + .seconds(8)
        for account in accounts {
            try Task.checkCancellation()
            guard !matches.full, .now < deadline else { break }
            // Account.notes includes nested folders. Ask Notes to filter in
            // place first. Some account types only support unfiltered IDs.
            let filtered = try? get(.accountNotes(account, phrase: matches.phrase), [.id])
            let candidates = filtered?.descriptorType == typeAEList ? filtered :
                try? get(.accountNotes(account, phrase: nil), [.id])
            guard let candidates, candidates.descriptorType == typeAEList else { continue }
            available = true
            for index in 0..<min(candidates.numberOfItems, 512) {
                try Task.checkCancellation()
                guard !matches.full, .now < deadline, bytes > 0 else { return }
                guard let id = try? candidates.atIndex(index + 1)?.checkedText(limit: 512) else { continue }
                let note = reader(id)
                guard let before = try? note.eligible(id: id, personalAccount: account),
                      let text = try? note.read(before, personalAccount: account) else { continue }
                bytes -= text.utf8.count
                guard bytes >= 0 else { return }
                var hit = try Snippets(matches.phrase)
                try? hit.add(text, title: before.title)
                if let line = hit.results.first { matches.appendResult(line) }
            }
        }
        try Task.checkCancellation()
        guard available else { throw MacLibraryUnavailable() }
    }
}

private struct NotesProcess: Sendable {
    let pid: pid_t

    static func running() async throws -> Self {
        try Task.checkCancellation()
        // Only fail early if Automation consent was explicitly denied. When Notes is
        // not yet running, macOS returns procNotFound (-600), so we must launch it first.
        let bundleTarget = NSAppleEventDescriptor(bundleIdentifier: "com.apple.Notes")
        if let bundleAddress = bundleTarget.aeDesc {
            let preflight = AEDeterminePermissionToAutomateTarget(
                bundleAddress, AEEventClass(kAECoreSuite), AEEventID(kAEGetData), false
            )
            if preflight == OSStatus(errAEEventNotPermitted) {
                throw MacLibraryUnavailable()
            }
        }

        var apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Notes")
            .filter { !$0.isTerminated }
        if apps.isEmpty {
            let url = URL(fileURLWithPath: "/System/Applications/Notes.app")
            if FileManager.default.fileExists(atPath: url.path) {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                configuration.hides = true
                configuration.addsToRecentItems = false
                _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                let waitUntil = ContinuousClock.now + .seconds(3)
                while apps.isEmpty, ContinuousClock.now < waitUntil {
                    try Task.checkCancellation()
                    try? await Task.sleep(for: .milliseconds(100))
                    apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Notes")
                        .filter { !$0.isTerminated }
                }
            }
        }
        guard let app = apps.first(where: { $0.bundleURL?.path == "/System/Applications/Notes.app" }) ?? apps.first else {
            throw MacLibraryUnavailable()
        }
        let pid = app.processIdentifier
        let consent: OSStatus = await Task.detached(priority: .userInitiated) {
            let target = NSAppleEventDescriptor(processIdentifier: pid)
            guard let address = target.aeDesc else { return OSStatus(errAEEventNotPermitted) }
            return AEDeterminePermissionToAutomateTarget(
                address, AEEventClass(kAECoreSuite), AEEventID(kAEGetData), true
            )
        }.value
        guard consent == noErr else { throw MacLibraryUnavailable() }
        try Task.checkCancellation()
        return Self(pid: pid)
    }

    // AppleScript cannot set kAEDoNotPromptForUserConsent on each get. Send
    // equivalent get events directly to the running PID, never prompting again.
    func catalog() -> NoteCatalog {
        let deadline = ContinuousClock.now + .seconds(15)
        return NoteCatalog { object, path in
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw MacLibraryUnavailable() }
            let ref = try object.reference(path)
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData),
                                               targetDescriptor: .init(processIdentifier: pid),
                                               returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            event.setParam(ref, forKeyword: AEKeyword(keyDirectObject))
            let quiet = NSAppleEventDescriptor.SendOptions(rawValue: UInt(kAEDoNotPromptForUserConsent))
            let reply = try event.sendEvent(options: [.waitForReply, .neverInteract, .dontRecord, quiet], timeout: 2)
            guard ContinuousClock.now < deadline else { throw MacLibraryUnavailable() }
            guard reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber)) == nil,
                  let value = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) else { throw MacLibraryUnavailable() }
            return value
        }
    }
}

// Object specifiers are pure descriptor construction. They can be inspected
// without starting Notes, checking consent or addressing a process.
extension NoteCatalog.Object {
    func reference(_ path: [NoteReader.Property]) throws -> NSAppleEventDescriptor {
        var ref = try base()
        for property in path {
            ref = try specifier(cProperty, formPropertyID, .init(typeCode: property.rawValue), in: ref)
        }
        return ref
    }

    private func base() throws -> NSAppleEventDescriptor {
        let account: OSType = 0x61636374 // acct
        let note: OSType = 0x6e6f7465    // note

        func every(_ kind: OSType, in parent: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
            var all = OSType(kAEAll)
            guard let key = NSAppleEventDescriptor(descriptorType: DescType(typeAbsoluteOrdinal),
                                                   bytes: &all, length: MemoryLayout<OSType>.size)
            else { throw MacLibraryUnavailable() }
            return try specifier(kind, formAbsolutePosition, key, in: parent)
        }

        switch self {
        case .accounts:
            return try every(account, in: .null())
        case let .account(id):
            return try specifier(account, formUniqueID, .init(string: id), in: .null())
        case let .accountNotes(id, phrase):
            let owner = try Self.account(id).base()
            guard let phrase else { return try every(note, in: owner) }
            return try specifier(note, formTest, matching(phrase), in: owner)
        case let .note(id):
            return try specifier(note, formUniqueID, .init(string: id), in: .null())
        }
    }

    // "whose password protected is false and plaintext contains phrase".
    // Shared notes stay available; the phrase is always a data descriptor.
    private func matching(_ phrase: String) throws -> NSAppleEventDescriptor {
        guard let current = NSAppleEventDescriptor(descriptorType: DescType(typeObjectBeingExamined), data: Data())
        else { throw MacLibraryUnavailable() }
        let terms = NSAppleEventDescriptor.list()
        for field in [NoteReader.Property.password, .plaintext] {
            let property = try specifier(cProperty, formPropertyID, .init(typeCode: field.rawValue), in: current)
            let comparison = NSAppleEventDescriptor.record()
            let operation = field == .plaintext ? kAEContains : kAEEquals
            comparison.setDescriptor(.init(enumCode: OSType(operation)), forKeyword: AEKeyword(keyAECompOperator))
            comparison.setDescriptor(property, forKeyword: AEKeyword(keyAEObject1))
            comparison.setDescriptor(field == .plaintext ? .init(string: phrase) : .init(boolean: false),
                                     forKeyword: AEKeyword(keyAEObject2))
            guard let term = comparison.coerce(toDescriptorType: DescType(typeCompDescriptor)) else {
                throw MacLibraryUnavailable()
            }
            terms.insert(term, at: terms.numberOfItems + 1)
        }
        let test = NSAppleEventDescriptor.record()
        test.setDescriptor(.init(enumCode: OSType(kAEAND)), forKeyword: AEKeyword(keyAELogicalOperator))
        test.setDescriptor(terms, forKeyword: AEKeyword(keyAELogicalTerms))
        guard let descriptor = test.coerce(toDescriptorType: DescType(typeLogicalDescriptor))
        else { throw MacLibraryUnavailable() }
        return descriptor
    }

    private func specifier(_ kind: OSType, _ form: Int, _ key: NSAppleEventDescriptor,
                           in parent: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(.init(typeCode: kind), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(.init(enumCode: OSType(form)), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(key, forKeyword: AEKeyword(keyAEKeyData))
        record.setDescriptor(parent, forKeyword: AEKeyword(keyAEContainer))
        guard let object = record.coerce(toDescriptorType: DescType(typeObjectSpecifier)) else { throw MacLibraryUnavailable() }
        return object
    }
}
