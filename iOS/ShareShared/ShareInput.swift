import Foundation
import HermesKit
import ImageIO
import UIKit
import UniformTypeIdentifiers

struct ShareInput: Sendable {
    struct File: Identifiable, Sendable {
        var id: URL { url }
        let url: URL
        let bytes: Int

        func thumbnail() -> CGImage? { ShareInput.thumbnail(url, size: 180) }
    }

    enum Problem: LocalizedError {
        case unsupported, size, count, tooLong
        var errorDescription: String? {
            switch self {
            case .unsupported: "Hermie couldn’t read this item. Try sharing a link, text, photo or file."
            case .size: "Share files up to 4 MB each and 16 MB in total."
            case .count: "Share up to eight items at a time."
            case .tooLong: "Select a shorter passage to share."
            }
        }
    }

    var title = ""
    var words = ""
    var files = [File]()

    func message(_ instruction: String) -> String {
        [ShareDelivery.literal(instruction), words].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    var link: URL? {
        guard !words.contains(where: \.isWhitespace), let url = URL(string: words),
              ["http", "https"].contains(url.scheme?.lowercased()), url.host() != nil else { return nil }
        return url
    }

    @MainActor
    static func load(_ items: [NSExtensionItem], into folder: URL) async throws -> ShareInput {
        let providers = items.flatMap { $0.attachments ?? [] }
        guard providers.count <= ShareDelivery.maxFiles else { throw Problem.count }
        var result = ShareInput()
        result.title = items.first?.attributedTitle?.string ?? ""
        var parts = [String]()
        for (index, provider) in providers.enumerated() {
            try Task.checkCancellation()
            let types = provider.registeredContentTypes
            let file = types.contains(.fileURL)
            if !file, types.contains(.url) {
                let url = try await webLink(provider)
                if !parts.contains(url) { parts.append(url) }
            } else if !file, types.contains(where: { $0.conforms(to: .plainText) }) {
                let text = try await plainText(provider)
                if !parts.contains(text) { parts.append(text) }
            } else if let type = types.first(where: { $0.conforms(to: .image) })
                        ?? types.first(where: { $0.conforms(to: .data) && !$0.conforms(to: .url) }) {
                let destination = folder.appending(path: String(index))
                do {
                    result.files.append(try await copy(provider, type: type, into: destination))
                } catch Problem.unsupported where type.conforms(to: .image) {
                    // Screenshots and markup can vend an in-memory UIImage only.
                    result.files.append(try await picture(provider, into: destination))
                }
            } else {
                // A file URL by itself isn't a grant to read a path supplied by a host.
                throw Problem.unsupported
            }
        }
        if providers.isEmpty, let text = items.first?.attributedContentText?.string { parts = [text] }
        result.words = ShareDelivery.literal(parts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines))
        guard !result.words.isEmpty || !result.files.isEmpty else { throw Problem.unsupported }
        guard result.words.utf8.count <= ShareDelivery.maxTextBytes else { throw Problem.tooLong }
        guard result.files.reduce(0, { $0 + $1.bytes }) <= ShareDelivery.maxTotalBytes else { throw Problem.size }
        return result
    }

    @MainActor private static func webLink(_ provider: NSItemProvider) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadObject(ofClass: NSURL.self) { item, _ in
                let url = item as? URL
                guard let url, ["http", "https"].contains(url.scheme?.lowercased()), url.host() != nil,
                      url.user == nil, url.password == nil else {
                    return continuation.resume(throwing: Problem.unsupported)
                }
                continuation.resume(returning: url.absoluteString)
            }
        }
    }

    @MainActor private static func plainText(_ provider: NSItemProvider) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadObject(ofClass: NSString.self) { item, _ in
                guard let text = item as? String else {
                    return continuation.resume(throwing: Problem.unsupported)
                }
                continuation.resume(returning: text)
            }
        }
    }

    @MainActor private static func copy(_ provider: NSItemProvider, type: UTType, into folder: URL) async throws -> File {
        let suggested = provider.suggestedName
        return try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                // Provider leases end as soon as this callback returns.
                guard let url else { return continuation.resume(throwing: Problem.unsupported) }
                do { continuation.resume(returning: try importFile(url, type: type, name: suggested, into: folder)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    @MainActor private static func picture(_ provider: NSItemProvider, into folder: URL) async throws -> File {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.image.identifier, options: nil) { item, _ in
                do {
                    let data: Data
                    if let bytes = item as? Data {
                        data = bytes
                    } else if let image = item as? UIImage,
                              let reduced = image.preparingThumbnail(of: CGSize(width: 2048, height: 2048)),
                              let bytes = reduced.jpegData(compressionQuality: 0.85) {
                        data = bytes
                    } else { throw Problem.unsupported }
                    guard data.count <= 30_000_000 else { throw Problem.size }
                    try ShareBox.prepare(folder)
                    let temp = folder.appending(path: "source")
                    try data.write(to: temp, options: .completeFileProtection)
                    defer { try? FileManager.default.removeItem(at: temp) }
                    continuation.resume(returning: try importFile(temp, type: .image, name: "Photo", into: folder))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private static func thumbnail(_ url: URL, size: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: size] as CFDictionary)
    }

    static func importFile(_ url: URL, type: UTType, name: String?, into folder: URL) throws -> File {
        let props = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard props.isRegularFile == true, props.isSymbolicLink != true, let bytes = props.fileSize, bytes > 0 else { throw Problem.unsupported }
        let image = type.conforms(to: .image)
        guard bytes <= (image ? 30_000_000 : ShareDelivery.maxFileBytes) else { throw Problem.size }
        try ShareBox.prepare(folder)
        let original = (name?.isEmpty == false ? name! : url.lastPathComponent) as NSString
        let safe = original.lastPathComponent.components(separatedBy: .controlCharacters).joined()
        var stem = String((safe as NSString).deletingPathExtension.prefix(85))
        if stem.isEmpty || stem.hasPrefix(".") { stem = image ? "Photo" : "File" }
        var suffix = type.preferredFilenameExtension ?? url.pathExtension
        let convert = image && (bytes > ShareDelivery.maxFileBytes || !["png", "jpg", "jpeg", "webp", "gif"].contains(suffix.lowercased()))
        if convert { suffix = "jpg" }
        let destination = folder.appending(component: stem + (suffix.isEmpty ? "" : "." + suffix))
        if convert {
            guard let reduced = thumbnail(url, size: 2048),
                  let file = CGImageDestinationCreateWithURL(destination as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw Problem.unsupported }
            CGImageDestinationAddImage(file, reduced, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            guard CGImageDestinationFinalize(file) else { throw Problem.unsupported }
        } else {
            try FileManager.default.copyItem(at: url, to: destination)
        }
        guard let count = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              count > 0, count <= ShareDelivery.maxFileBytes else { throw Problem.size }
        return File(url: destination, bytes: count)
    }
}
