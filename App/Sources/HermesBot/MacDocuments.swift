import CoreServices
import Foundation
import HermesBotCore
import HermesKit
import PDFKit
import UniformTypeIdentifiers

private enum DocumentFolder {
    fileprivate static func localOnly<T>(_ body: () throws -> T) throws -> T {
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        guard previous >= 0, setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { throw MacLibraryUnavailable() }
        defer { setiopolicy_np(policy, IOPOL_SCOPE_THREAD, previous) }
        return try body()
    }

    // The system's per-user temporary directory has a /var alias on macOS.
    fileprivate static func localPath(_ value: String) -> String {
        value.hasPrefix("/var/") ? "/private" + value : value
    }
}

private struct DocumentScan {
    var remainingBytes: Int
    var remainingPages: Int
    let maxSize: Int
    let deadline: ContinuousClock.Instant

    fileprivate func unchanged(_ fd: Int32, _ then: stat) throws {
        var now = stat()
        guard fstat(fd, &now) == 0, now.st_dev == then.st_dev, now.st_ino == then.st_ino,
              now.st_mode == then.st_mode, now.st_size == then.st_size, now.st_flags == then.st_flags,
              now.st_ctimespec.tv_sec == then.st_ctimespec.tv_sec,
              now.st_ctimespec.tv_nsec == then.st_ctimespec.tv_nsec else { throw MacLibraryUnavailable() }
    }

    private func checkTime() throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw MacLibraryUnavailable() }
    }

    fileprivate mutating func readDocument(_ fd: Int32, size: off_t, name: String, pdf: Bool,
                                           matches: inout Snippets) throws {
        guard size >= 0, size <= maxSize, size <= remainingBytes else { throw MacLibraryUnavailable() }
        remainingBytes -= Int(size)
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try file.read(upToCount: Int(size) + 1) ?? Data()
        guard data.count == size else { throw MacLibraryUnavailable() }

        if pdf {
            guard data.starts(with: "%PDF-".utf8), let document = PDFDocument(data: data),
                  !document.isEncrypted, document.allowsCopying,
                  document.pageCount > 0, document.pageCount <= remainingPages else { throw MacLibraryUnavailable() }
            remainingPages -= document.pageCount
            for index in 0..<document.pageCount {
                try checkTime()
                guard let text = document.page(at: index)?.string,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      text.utf8.count <= remainingBytes else { throw MacLibraryUnavailable() }
                remainingBytes -= text.utf8.count
                try matches.add(text, title: name)
            }
        } else {
            guard let text = String(data: data, encoding: .utf8) else { throw MacLibraryUnavailable() }
            try matches.add(text, title: name)
        }
        try checkTime()
    }
}

/// Check each Spotlight result against the current file before displaying it.
enum DocumentSpotlight {
    private static let limit = 128

    static func expression(_ phrase: String) -> String {
        var literal = ""
        for character in phrase.unicodeScalars {
            if "\\\"*?".unicodeScalars.contains(character) { literal.append("\\") }
            literal.unicodeScalars.append(character)
        }
        return #"(kMDItemFSName == "*\#(literal)*"cd || kMDItemTextContent == "*\#(literal)*"cd)"#
    }

    static func search(_ matches: inout Snippets) throws {
        guard let query = MDQueryCreate(nil, expression(matches.phrase) as CFString, nil, nil) else {
            throw MacLibraryUnavailable()
        }
        MDQuerySetSearchScope(query, [kMDQueryScopeComputerIndexed as String] as CFArray, 0)
        MDQuerySetMaxCount(query, limit)
        guard MDQueryExecute(query, 0) else { throw MacLibraryUnavailable() }
        let deadline = ContinuousClock.now + .seconds(4)
        while !MDQueryIsGatheringComplete(query), .now < deadline, !Task.isCancelled {
            CFRunLoopRunInMode(.defaultMode, 0.05, true)
        }
        let finished = MDQueryIsGatheringComplete(query)
        MDQueryStop(query)
        try Task.checkCancellation()
        guard finished || MDQueryGetResultCount(query) > 0 else { throw MacLibraryUnavailable() }
        let paths = (0..<min(limit, MDQueryGetResultCount(query))).compactMap { index -> String? in
            guard let pointer = MDQueryGetResultAtIndex(query, index) else { return nil }
            let item = Unmanaged<MDItem>.fromOpaque(pointer).takeUnretainedValue()
            return MDItemCopyAttribute(item, kMDItemPath) as? String
        }
        try collect(paths, matches: &matches)
    }

    static func collect(_ paths: [String], matches: inout Snippets) throws {
        try DocumentFolder.localOnly {
            let deadline = ContinuousClock.now + .seconds(3)
            var scan = DocumentScan(remainingBytes: 32 * 1024 * 1024, remainingPages: 300,
                                    maxSize: 8 * 1024 * 1024, deadline: deadline)
            for path in paths.prefix(limit) {
                try Task.checkCancellation()
                guard !matches.full, .now < deadline else { break }
                let local = DocumentFolder.localPath(path)
                guard local.hasPrefix("/"), !local.utf8.contains(0) else { continue }
                let resolved = URL(fileURLWithPath: local).resolvingSymlinksInPath().path
                guard !DocumentLookup.isBlockedSecretPath(path, resolved: resolved) else { continue }
                let name = (local as NSString).lastPathComponent
                guard !name.isEmpty, name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { continue }
                let fd = open(local, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard fd >= 0 else { continue }
                defer { close(fd) }
                var info = stat()
                var volume = statfs()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      info.st_flags & UInt32(SF_DATALESS) == 0,
                      fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { continue }

                let ext = (name as NSString).pathExtension.lowercased()
                var excerpt = try Snippets(matches.phrase)
                if ["txt", "md", "markdown", "pdf"].contains(ext) ||
                    UTType(filenameExtension: ext)?.conforms(to: .plainText) == true {
                    try? scan.readDocument(fd, size: info.st_size, name: name, pdf: ext == "pdf", matches: &excerpt)
                }
                try Task.checkCancellation()
                guard (try? scan.unchanged(fd, info)) != nil else { continue }
                matches.appendResult(excerpt.results.first ?? name)
            }
        }
    }

    static func paths(for phrase: String, maxCount: Int) throws -> [String] {
        guard let query = MDQueryCreate(nil, expression(phrase) as CFString, nil, nil) else {
            throw MacLibraryUnavailable()
        }
        MDQuerySetSearchScope(query, [kMDQueryScopeComputerIndexed as String] as CFArray, 0)
        MDQuerySetMaxCount(query, maxCount)
        guard MDQueryExecute(query, 0) else { throw MacLibraryUnavailable() }
        let deadline = ContinuousClock.now + .seconds(4)
        while !MDQueryIsGatheringComplete(query), .now < deadline, !Task.isCancelled {
            CFRunLoopRunInMode(.defaultMode, 0.05, true)
        }
        let finished = MDQueryIsGatheringComplete(query)
        MDQueryStop(query)
        try Task.checkCancellation()
        guard finished || MDQueryGetResultCount(query) > 0 else { throw MacLibraryUnavailable() }
        let count = min(maxCount, MDQueryGetResultCount(query))
        var paths: [String] = []
        for index in 0..<count {
            guard let pointer = MDQueryGetResultAtIndex(query, index) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(pointer).takeUnretainedValue()
            if let path = MDItemCopyAttribute(item, kMDItemPath) as? String, !path.isEmpty {
                paths.append(path)
            }
        }
        return paths
    }
}

// MARK: - Rich file lookup

struct FileSearchResult: Equatable, Sendable {
    let path: String
    let size: Int64
    let modified: Date
    let excerpt: String?
}

private enum DocumentLoadError: Error {
    case missing
    case notLocal
    case tooLarge
    case unsupported
    case encryptedPDF
    case invalidUTF8
    case failed
}

private enum DocumentLookupSupport {
    static let maxFileBytes: Int64 = 8 * 1024 * 1024
    static let directPreviewBytes = 55_000
    static let maxPages = 300

    static func isTextExtension(_ ext: String) -> Bool {
        let known: Set<String> = [
            "txt", "text", "md", "markdown", "rst", "csv", "tsv", "json", "jsonl", "xml", "plist",
            "yaml", "yml", "toml", "ini", "cfg", "conf", "log", "env",
            "html", "htm", "css", "scss", "less", "svg",
            "js", "jsx", "ts", "tsx", "mjs", "cjs", "swift", "py", "rb", "go", "rs", "java", "kt",
            "c", "h", "cc", "cpp", "hpp", "m", "mm", "cs", "php", "pl", "lua", "sh", "bash", "zsh",
            "fish", "sql", "graphql", "proto", "tex", "diff", "patch"
        ]
        if known.contains(ext) { return true }
        let binary: Set<String> = [
            "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "bmp", "ico", "icns",
            "zip", "gz", "tar", "bz2", "xz", "7z", "rar", "dmg", "pkg",
            "mp3", "mp4", "mov", "m4a", "wav", "aiff", "flac", "ogg",
            "pages", "numbers", "key", "docx", "xlsx", "pptx", "epub",
            "db", "sqlite", "bin", "class", "o", "so", "dylib", "wasm", "woff", "woff2", "ttf", "otf"
        ]
        if binary.contains(ext) { return false }
        // Unknown extensions may still be plain UTF-8 text. The reader
        // verifies UTF-8 and rejects NUL bytes before showing content.
        return true
    }

    static func containsNUL(_ data: Data) -> Bool {
        data.contains(0)
    }

    static func isPDF(_ ext: String) -> Bool { ext.lowercased() == "pdf" }

    static func modifiedDate(_ info: stat) -> Date {
        Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
            + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
    }

    static func unchanged(_ fd: Int32, _ then: stat) -> Bool {
        var now = stat()
        return fstat(fd, &now) == 0 && now.st_dev == then.st_dev && now.st_ino == then.st_ino
            && now.st_mode == then.st_mode && now.st_size == then.st_size
            && now.st_flags == then.st_flags
            && now.st_ctimespec.tv_sec == then.st_ctimespec.tv_sec
            && now.st_ctimespec.tv_nsec == then.st_ctimespec.tv_nsec
    }

    static func openLocal(path: String, followSymlinks: Bool) -> (fd: Int32, info: stat)? {
        let local = DocumentFolder.localPath(path)
        guard local.hasPrefix("/"), !local.utf8.contains(0) else { return nil }
        let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followSymlinks ? 0 : O_NOFOLLOW_ANY)
        let fd = open(local, flags)
        guard fd >= 0 else { return nil }
        var info = stat()
        var volume = statfs()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              fstatfs(fd, &volume) == 0 else {
            close(fd)
            return nil
        }
        guard info.st_flags & UInt32(SF_DATALESS) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            close(fd)
            return nil
        }
        return (fd, info)
    }

    static func readData(fd: Int32, count: Int) throws -> Data {
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try handle.read(upToCount: count) ?? Data()
    }

    static func decodeUTF8Prefix(_ data: Data, maxBytes: Int) -> String? {
        let prefix = Data(data.prefix(maxBytes))
        if let text = String(data: prefix, encoding: .utf8) { return text }
        for drop in 1...3 where prefix.count >= drop {
            if let text = String(data: prefix.prefix(prefix.count - drop), encoding: .utf8) { return text }
        }
        return nil
    }

    static func extractPDF(_ data: Data, maxPages: Int, deadline: ContinuousClock.Instant) throws -> String {
        guard data.starts(with: "%PDF-".utf8), let document = PDFDocument(data: data),
              !document.isEncrypted, document.allowsCopying,
              document.pageCount > 0, document.pageCount <= maxPages else {
            throw DocumentLoadError.encryptedPDF
        }
        var pages: [String] = []
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw DocumentLoadError.failed }
            if let text = document.page(at: index)?.string,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                pages.append(text)
            }
        }
        return pages.joined(separator: "\n\n")
    }

    static func loadFullText(path: String, followSymlinks: Bool,
                             deadline: ContinuousClock.Instant = .now + .seconds(5)) throws -> (text: String, size: Int64, modified: Date) {
        let ext = (path as NSString).pathExtension.lowercased()
        let pdf = isPDF(ext)
        guard pdf || isTextExtension(ext) else { throw DocumentLoadError.unsupported }
        let local = DocumentFolder.localPath(path)
        guard local.hasPrefix("/"), !local.utf8.contains(0) else { throw DocumentLoadError.missing }
        let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followSymlinks ? 0 : O_NOFOLLOW_ANY)
        let fd = open(local, flags)
        guard fd >= 0 else { throw DocumentLoadError.missing }
        defer { close(fd) }
        var info = stat()
        var volume = statfs()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw DocumentLoadError.unsupported }
        guard info.st_flags & UInt32(SF_DATALESS) == 0,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw DocumentLoadError.notLocal
        }
        guard info.st_size >= 0, info.st_size <= maxFileBytes else { throw DocumentLoadError.tooLarge }
        let data = try readData(fd: fd, count: Int(info.st_size))
        guard data.count == Int(info.st_size) else { throw DocumentLoadError.failed }
        let modified = modifiedDate(info)
        let text: String
        if pdf {
            text = try extractPDF(data, maxPages: maxPages, deadline: deadline)
        } else {
            guard let decoded = String(data: data, encoding: .utf8) else { throw DocumentLoadError.invalidUTF8 }
            text = decoded
        }
        return (text, Int64(info.st_size), modified)
    }

    static func loadTextPreview(path: String, followSymlinks: Bool,
                                byteLimit: Int) throws -> (text: String, truncated: Bool, size: Int64, modified: Date) {
        let local = DocumentFolder.localPath(path)
        guard local.hasPrefix("/"), !local.utf8.contains(0) else { throw DocumentLoadError.missing }
        let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followSymlinks ? 0 : O_NOFOLLOW_ANY)
        let fd = open(local, flags)
        guard fd >= 0 else { throw DocumentLoadError.missing }
        defer { close(fd) }
        var info = stat()
        var volume = statfs()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw DocumentLoadError.unsupported }
        guard info.st_flags & UInt32(SF_DATALESS) == 0,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw DocumentLoadError.notLocal
        }
        guard info.st_size >= 0 else { throw DocumentLoadError.failed }
        let truncated = info.st_size > Int64(byteLimit)
        let toRead = Int(min(Int64(info.st_size), Int64(byteLimit + 4)))
        let data = try readData(fd: fd, count: toRead)
        guard !containsNUL(data) else { throw DocumentLoadError.unsupported }
        guard let text = decodeUTF8Prefix(data, maxBytes: byteLimit) else { throw DocumentLoadError.invalidUTF8 }
        return (text, truncated, Int64(info.st_size), modifiedDate(info))
    }

    static func errorMessage(_ error: Error, path: String) -> String {
        switch error as? DocumentLoadError {
        case .missing: return "Path not found: \(path)"
        case .notLocal: return "File isn't downloaded locally (stored in iCloud): \(path)"
        case .tooLarge: return "File is too large to read (limit 8 MB): \(path)"
        case .unsupported: return "Unsupported or binary file: \(path)"
        case .encryptedPDF: return "PDF is encrypted, damaged or doesn't allow copying: \(path)"
        case .invalidUTF8: return "File is not valid UTF-8 text: \(path)"
        default: return "Could not read file: \(path)"
        }
    }
}

enum DocumentLookup {
    static func isBlockedSecretPath(_ expanded: String, resolved: String) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path.lowercased()
        let candidates = [URL(fileURLWithPath: expanded).standardizedFileURL.path.lowercased(),
                          URL(fileURLWithPath: resolved).standardizedFileURL.path.lowercased()]
        let secretDirs = [
            home + "/.ssh",
            home + "/.gnupg",
            home + "/.aws",
            home + "/library/keychains",
        ]
        for path in candidates {
            for dir in secretDirs where path == dir || path.hasPrefix(dir + "/") {
                return true
            }
            let name = (path as NSString).lastPathComponent
            if name == ".netrc" || name == ".env" || name.hasPrefix(".env.")
                || name.hasSuffix(".pem") || name.hasSuffix(".key") || name.hasSuffix(".p12") {
                return true
            }
        }
        return false
    }

    static func directPath(_ rawPath: String, words: String, limit: Int) throws -> String {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let local = DocumentFolder.localPath(expanded)
        let resolved = URL(fileURLWithPath: local).resolvingSymlinksInPath().path
        if isBlockedSecretPath(expanded, resolved: resolved) {
            return "Refused to read sensitive credential path: \(expanded)"
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: local, isDirectory: &isDirectory) else {
            return "Path not found: \(expanded)"
        }
        if isDirectory.boolValue {
            return try listDirectory(URL(fileURLWithPath: local, isDirectory: true), displayedPath: expanded,
                                     words: words, limit: limit)
        }
        let ext = (expanded as NSString).pathExtension.lowercased()
        let phrase = words.trimmingCharacters(in: .whitespacesAndNewlines)
        if !phrase.isEmpty {
            do {
                let document = try DocumentLookupSupport.loadFullText(path: expanded, followSymlinks: true)
                return grepOutput(path: expanded, text: document.text, words: phrase, limit: limit)
            } catch {
                return DocumentLookupSupport.errorMessage(error, path: expanded)
            }
        }
        if DocumentLookupSupport.isPDF(ext) {
            do {
                let document = try DocumentLookupSupport.loadFullText(path: expanded, followSymlinks: true)
                let header = "\(expanded)\nSize: \(MacOutput.byteCount(document.size)) · Modified: \(MacDate.stamp(document.modified))\n---\n"
                let body = MacOutput.clip(document.text, maxBytes: 55_000, suffix: "\n...[truncated]")
                return MacOutput.clip(header + body, maxBytes: MacOutput.maxBytes)
            } catch {
                return DocumentLookupSupport.errorMessage(error, path: expanded)
            }
        }
        guard DocumentLookupSupport.isTextExtension(ext) || ext.isEmpty else {
            return "Unsupported or binary file: \(expanded)"
        }
        do {
            let preview = try DocumentLookupSupport.loadTextPreview(
                path: expanded, followSymlinks: true, byteLimit: DocumentLookupSupport.directPreviewBytes)
            let size = MacOutput.byteCount(preview.size)
            var header = "\(expanded)\nSize: \(size) · Modified: \(MacDate.stamp(preview.modified))\n---\n"
            let suffix = "\n...[truncated]"
            let body: String
            if preview.truncated {
                let budget = DocumentLookupSupport.directPreviewBytes - suffix.utf8.count
                body = MacOutput.clip(preview.text, maxBytes: budget, suffix: "") + suffix
            } else {
                body = preview.text
            }
            header += body
            return MacOutput.clip(header, maxBytes: MacOutput.maxBytes)
        } catch {
            return DocumentLookupSupport.errorMessage(error, path: expanded)
        }
    }

    static func listDirectory(_ url: URL, displayedPath: String? = nil, words: String, limit: Int,
                              timeZone: TimeZone = .current) throws -> String {
        let path = url.path
        let names: [String]
        do {
            names = try DocumentFolder.localOnly {
                try FileManager.default.contentsOfDirectory(atPath: path)
            }
        } catch {
            return "Could not read directory: \(displayedPath ?? path)"
        }
        struct Entry {
            let name: String
            let isDirectory: Bool
            let isLink: Bool
            let size: Int64
            let modified: Date
        }
        let phrase = words.trimmingCharacters(in: .whitespacesAndNewlines)
        var entries: [Entry] = []
        for name in names where name != ".DS_Store" {
            if !phrase.isEmpty, !MacOutput.matches(name, phrase) { continue }
            let full = (path as NSString).appendingPathComponent(name)
            var info = stat()
            guard lstat(DocumentFolder.localPath(full), &info) == 0 else { continue }
            let kind = info.st_mode & S_IFMT
            let isDirectory = kind == S_IFDIR
            let isLink = kind == S_IFLNK
            entries.append(Entry(name: name,
                                 isDirectory: isDirectory,
                                 isLink: isLink,
                                 size: isDirectory ? 0 : Int64(info.st_size),
                                 modified: DocumentLookupSupport.modifiedDate(info)))
        }
        entries.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        let shown = Array(entries.prefix(limit))
        let display = displayedPath ?? path
        var header = "Directory: \(display) — \(entries.count) \(entries.count == 1 ? "entry" : "entries")"
        if shown.count < entries.count { header += " (showing \(shown.count))" }
        var blocks = [header]
        if shown.isEmpty {
            blocks.append("No entries found.")
            return MacOutput.join(blocks)
        }
        for entry in shown {
            let kind = entry.isDirectory ? "[dir]" : (entry.isLink ? "[link]" : "[file]")
            let size = entry.isDirectory ? "" : "  \(MacOutput.byteCount(entry.size))"
            let modified = entry.modified > Date(timeIntervalSince1970: 0)
                ? MacDate.stamp(entry.modified, timeZone: timeZone) : "—"
            blocks.append("\(kind) \(entry.name)\(size)  \(modified)")
        }
        return MacOutput.join(blocks)
    }

    static func grepOutput(path: String, text: String, words: String, limit: Int) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var hits: [String] = []
        var total = 0
        for (index, raw) in lines.enumerated() {
            let line = String(raw).replacingOccurrences(of: "\r", with: "")
            guard MacOutput.matches(line, words) else { continue }
            total += 1
            guard hits.count < limit else { continue }
            let excerpt = MacOutput.excerptAround(line, phrase: words, radius: 200)
            hits.append("\(index + 1): \(excerpt)")
        }
        guard total > 0 else {
            return "No lines matching \"\(MacOutput.flatten(words))\" in \(path)."
        }
        var header = "\(path) — \(total) \(total == 1 ? "line" : "lines") matching \"\(MacOutput.flatten(words))\""
        if hits.count < total { header += " (showing \(hits.count))" }
        return MacOutput.join([header] + hits)
    }

    static func recentFiles(home: URL, limit: Int, timeZone: TimeZone = .current) -> String {
        struct Item {
            let path: String
            let size: Int64
            let modified: Date
        }
        let folders = ["Desktop", "Documents", "Downloads"].map {
            home.appending(path: $0, directoryHint: .isDirectory)
        }
        var items: [Item] = []
        for folder in folders {
            let path = folder.path
            let names = (try? DocumentFolder.localOnly {
                try FileManager.default.contentsOfDirectory(atPath: path)
            }) ?? []
            for name in names where !name.hasPrefix(".") {
                let full = (path as NSString).appendingPathComponent(name)
                var info = stat()
                guard lstat(DocumentFolder.localPath(full), &info) == 0,
                      info.st_mode & S_IFMT == S_IFREG else { continue }
                guard info.st_flags & UInt32(SF_DATALESS) == 0 else { continue }
                items.append(Item(path: full,
                                  size: Int64(info.st_size),
                                  modified: DocumentLookupSupport.modifiedDate(info)))
            }
        }
        items.sort { lhs, rhs in
            if lhs.modified != rhs.modified { return lhs.modified > rhs.modified }
            return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }
        let shown = Array(items.prefix(limit))
        guard !shown.isEmpty else {
            return "No recent files found in Desktop, Documents or Downloads."
        }
        var header = "Recent files — \(shown.count)"
        if items.count > shown.count { header += " of \(items.count)" }
        var blocks = [header]
        for item in shown {
            blocks.append("\(MacDate.stamp(item.modified, timeZone: timeZone))  \(MacOutput.byteCount(item.size))  \(item.path)")
        }
        return MacOutput.join(blocks)
    }

    static func collectMatches(paths: [String], phrase: String, limit: Int,
                               deadline: ContinuousClock.Instant? = nil) throws -> [FileSearchResult] {
        try DocumentFolder.localOnly {
            let end = deadline ?? (ContinuousClock.now + .seconds(4))
            var results: [FileSearchResult] = []
            var seen = Set<String>()
            var remainingBytes = 32 * 1024 * 1024
            var remainingPages = DocumentLookupSupport.maxPages
            for path in paths {
                try Task.checkCancellation()
                guard results.count < limit, ContinuousClock.now < end else { break }
                guard seen.insert(path).inserted else { continue }
                let local = DocumentFolder.localPath(path)
                guard local.hasPrefix("/"), !local.utf8.contains(0) else { continue }
                let resolved = URL(fileURLWithPath: local).resolvingSymlinksInPath().path
                guard !DocumentLookup.isBlockedSecretPath(path, resolved: resolved) else { continue }
                let name = (local as NSString).lastPathComponent
                guard !name.isEmpty, name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { continue }
                let fd = open(local, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard fd >= 0 else { continue }
                defer { close(fd) }
                var info = stat()
                var volume = statfs()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      info.st_flags & UInt32(SF_DATALESS) == 0,
                      fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { continue }
                guard info.st_size >= 0 else { continue }
                let size = Int64(info.st_size)
                let modified = DocumentLookupSupport.modifiedDate(info)
                let ext = (name as NSString).pathExtension.lowercased()
                var excerpt: String?
                if size <= DocumentLookupSupport.maxFileBytes, size <= remainingBytes {
                    let pdf = DocumentLookupSupport.isPDF(ext)
                    let isText = DocumentLookupSupport.isTextExtension(ext)
                    if pdf || isText {
                        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                        let data = (try? file.read(upToCount: Int(size))) ?? Data()
                        if data.count == Int(size) {
                            var content: String?
                            if pdf {
                                if let document = PDFDocument(data: data), !document.isEncrypted,
                                   document.allowsCopying, document.pageCount > 0,
                                   document.pageCount <= remainingPages {
                                    remainingBytes -= Int(size)
                                    remainingPages -= document.pageCount
                                    var pages: [String] = []
                                    for index in 0..<document.pageCount {
                                        guard ContinuousClock.now < end, !Task.isCancelled else { break }
                                        if let text = document.page(at: index)?.string, !text.isEmpty {
                                            pages.append(text)
                                        }
                                    }
                                    content = pages.joined(separator: "\n\n")
                                }
                            } else if let text = String(data: data, encoding: .utf8) {
                                remainingBytes -= Int(size)
                                content = text
                            }
                            if let content, !content.isEmpty {
                                if MacOutput.matches(content, phrase) {
                                    excerpt = MacOutput.excerptAround(content, phrase: phrase, radius: 150)
                                } else if MacOutput.matches(name, phrase) {
                                    excerpt = MacOutput.excerpt(content, maxChars: 300)
                                }
                            }
                        }
                    }
                }
                let unchanged = DocumentLookupSupport.unchanged(fd, info)
                try Task.checkCancellation()
                guard unchanged else { continue }
                results.append(FileSearchResult(path: path, size: size, modified: modified, excerpt: excerpt))
            }
            return results
        }
    }

    static func formatMatches(_ results: [FileSearchResult], phrase: String, limit: Int,
                              timeZone: TimeZone = .current) -> String {
        let shown = Array(results.prefix(limit))
        guard !shown.isEmpty else {
            return "No files found matching \"\(MacOutput.flatten(phrase))\"."
        }
        var header = "Files matching \"\(MacOutput.flatten(phrase))\" — \(shown.count)"
        if results.count > shown.count { header += " of \(results.count)" }
        var blocks = [header]
        for result in shown {
            var block = result.path
            block += "\n  \(MacOutput.byteCount(result.size)) · Modified: \(MacDate.stamp(result.modified, timeZone: timeZone))"
            if let excerpt = result.excerpt, !excerpt.isEmpty {
                block += "\n  \(excerpt)"
            }
            blocks.append(block)
        }
        return MacOutput.join(blocks)
    }
}

extension MacLibrary {
    static func files(_ lookup: MacLookup) async throws -> String {
        try Task.checkCancellation()
        let filter = lookup.filter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let words = lookup.words.trimmingCharacters(in: .whitespacesAndNewlines)
        if filter.hasPrefix("/") || filter.hasPrefix("~") {
            let limit = MacOutput.limit(lookup.limit, defaultValue: 50, maximum: 200)
            return try DocumentLookup.directPath(filter, words: words, limit: limit)
        }
        if words.isEmpty {
            let limit = MacOutput.limit(lookup.limit, defaultValue: 25, maximum: 100)
            return DocumentLookup.recentFiles(home: FileManager.default.homeDirectoryForCurrentUser, limit: limit)
        }
        let limit = MacOutput.limit(lookup.limit, defaultValue: 25, maximum: 100)
        let paths = try DocumentSpotlight.paths(for: words, maxCount: min(max(limit * 4, 256), 512))
        let results = try DocumentLookup.collectMatches(paths: paths, phrase: words, limit: limit)
        return DocumentLookup.formatMatches(results, phrase: words, limit: limit)
    }
}
