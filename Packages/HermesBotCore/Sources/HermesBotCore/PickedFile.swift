#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import HermesBotUI
import HermesKit
import SwiftUI
import UniformTypeIdentifiers

/// A file the person picked to send with a message, read and ready to hand to the gateway.
public struct PickedFile: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let name: String
    public let data: Data
    /// Its kind as the gateway is told it, such as "text/plain".
    let type: String
    /// A kind of picture the gateway takes as a picture, for a bot that can see to look at.
    public let isPicture: Bool

    public static func == (one: PickedFile, other: PickedFile) -> Bool { one.id == other.id }

    /// The most a picture may weigh to be fetched for showing. Anything larger is a file.
    public nonisolated static let pictureLimit = 15_000_000

    public nonisolated static func readShare(_ urls: [URL]) throws -> [PickedFile] {
        try urls.map { try read($0).get() }
    }

    enum Problem: Error {
        case tooLarge(String)
        case unreadable(String)

        var text: String {
            switch self {
            case .tooLarge(let name): "\(name) is too large to attach. The most is 25 MB, and 15 MB for a picture."
            case .unreadable(let name): "\(name) couldn't be read."
            }
        }
    }

    /// Said of photos picked or taken that could not be had at all: `lost` of them, with `had`
    /// more that could. They have no names a person would know, and why is not known.
    static func couldNotHave(_ lost: Int, besides had: Int) -> String? {
        if lost < 1 { return nil }
        if had == 0 { return lost == 1 ? "That photo couldn't be attached." : "Those photos couldn't be attached." }
        return lost == 1 ? "1 photo couldn't be attached." : "\(lost) photos couldn't be attached."
    }

    /// Reads a file from disk. A picture of a kind the gateway does not take as one (a
    /// photo in HEIC, a TIFF) is turned into a JPEG so the bot can look at it.
    nonisolated static func read(_ url: URL) -> Result<PickedFile, Problem> {
        let name = url.lastPathComponent
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true else {
            return .failure(.unreadable(name))
        }
        guard (values.fileSize ?? 0) <= GatewayClient.attachmentLimit else { return .failure(.tooLarge(name)) }
        guard let data = try? Data(contentsOf: url) else { return .failure(.unreadable(name)) }
        let ending = url.pathExtension.lowercased()
        // Read whole, it is checked again: the size asked of the disk may be out of date.
        guard data.count <= GatewayClient.attachmentLimit else { return .failure(.tooLarge(name)) }
        if GatewayClient.pictureEndings.contains(ending) {
            // No larger than this app will show again once it is in the chat.
            guard data.count <= PickedFile.pictureLimit else { return .failure(.tooLarge(name)) }
            return .success(PickedFile(name: name, data: data, type: mime(for: ending), isPicture: true))
        }
        if ["heic", "heif", "tiff", "tif"].contains(ending), let jpeg = jpeg(from: data) {
            guard jpeg.count <= PickedFile.pictureLimit else { return .failure(.tooLarge(name)) }
            return .success(PickedFile(name: (name as NSString).deletingPathExtension + ".jpg", data: jpeg, type: "image/jpeg", isPicture: true))
        }
        return .success(PickedFile(name: name, data: data, type: mime(for: ending), isPicture: false))
    }

    /// As the gateway's session authority takes it: that route holds png, jpeg, gif and
    /// webp as pictures, so a BMP goes as a PNG. Anything else is as it was.
    nonisolated func asHeldPicture() throws -> PickedFile {
        guard isPicture, (name as NSString).pathExtension.lowercased() == "bmp" else { return self }
        switch Self.picture(data, named: (name as NSString).deletingPathExtension + ".png") {
        case .success(let png): return png
        // Said of the file as it was picked.
        case .failure(.tooLarge): throw GatewayError.rejected(code: 0, message: Problem.tooLarge(name).text)
        case .failure(.unreadable): throw GatewayError.rejected(code: 0, message: Problem.unreadable(name).text)
        }
    }

    /// A picture that was pasted as a picture, with no file behind it.
    /// `data` is a PNG, or a TIFF as the pasteboard often holds a copied picture, which
    /// is made into a PNG here.
    nonisolated static func picture(_ data: Data, named name: String) -> Result<PickedFile, Problem> {
        var png = data
        if !data.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
            #if canImport(AppKit)
            guard data.count <= 4 * GatewayClient.attachmentLimit,
                  let made = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
            else { return .failure(.unreadable(name)) }
            png = made
            #elseif canImport(UIKit)
            guard data.count <= 4 * GatewayClient.attachmentLimit, let made = UIImage(data: data)?.pngData() else { return .failure(.unreadable(name)) }
            png = made
            #else
            return .failure(.unreadable(name))
            #endif
        }
        guard png.count <= PickedFile.pictureLimit else { return .failure(.tooLarge(name)) }
        return .success(PickedFile(name: name, data: png, type: "image/png", isPicture: true))
    }

    /// A photo of a kind the gateway does not take, as a JPEG the right way up. Its size
    /// is looked at before any of it is unpacked, and it is made no larger than a bot
    /// needs to look at.
    private nonisolated static func jpeg(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let about = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = about[kCGImagePropertyPixelWidth] as? Int, let height = about[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 20_000, height <= 20_000, width * height <= 80_000_000
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        #if canImport(AppKit)
        return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.9])
        #elseif canImport(UIKit)
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.9)
        #else
        return nil
        #endif
    }

    private nonisolated static func mime(for ending: String) -> String {
        UTType(filenameExtension: ending)?.preferredMIMEType ?? "application/octet-stream"
    }
}
