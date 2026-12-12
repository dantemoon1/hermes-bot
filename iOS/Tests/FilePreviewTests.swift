import Foundation
import Testing
import UIKit
@testable import Hermes_Bot

/// What a tap on a file a bot handed over may open in Quick Look: only a picture or a video,
/// by its name and then by its bytes, never anything else Quick Look could show.
@Suite(.timeLimit(.minutes(1)))
struct FilePreviewTests {
    /// The pretend gateway's made-up clip (`Tools/make-pretend-video.swift`).
    private static var clip: Data {
        get throws {
            let tools = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            return try Data(contentsOf: tools.appendingPathComponent("Tools/pretend/watering.mp4"))
        }
    }

    private static var png: Data {
        UIGraphicsImageRenderer(size: CGSize(width: 8, height: 6)).pngData { context in
            UIColor.systemGreen.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 6))
        }
    }

    @Test func kindsAreByName() {
        #expect(FilePreview.kind(of: "/demo/beds.PNG") == .picture)
        #expect(FilePreview.kind(of: "drip line.mov") == .video)
        #expect(FilePreview.kind(of: "a.m4v") == .video)
        #expect(FilePreview.kind(of: "watering.mp4") == .video)
        for other in ["page.html", "clip.mp4.html", "plan.pdf", "drawing.svg", "model.usdz", "list.m3u8", "song.m4a", "mp4"] {
            #expect(FilePreview.kind(of: other) == nil, "\(other)")
        }
    }

    @Test func bytesMustAgree() throws {
        let clip = try Self.clip
        #expect(FilePreview.holds(.video, clip))
        #expect(!FilePreview.holds(.picture, clip))
        #expect(FilePreview.holds(.picture, Self.png))
        #expect(!FilePreview.holds(.video, Self.png))
        let page = Data("<html><script>alert(1)</script></html>".utf8)
        #expect(!FilePreview.holds(.video, page))
        #expect(!FilePreview.holds(.picture, page))
        #expect(!FilePreview.holds(.video, Data("ftyp".utf8)))
    }

    @Test func aPlayableVideoIsWritten() async throws {
        let place = try await FilePreview.ready(try Self.clip, named: "../watering.mp4", as: .video)
        defer { FilePreview.letGo(place) }
        // Under a plain name, in a folder of its own.
        #expect(place.lastPathComponent == "_watering.mp4")
        #expect(place.deletingLastPathComponent().lastPathComponent.hasPrefix("handed-"))
        #expect(try Data(contentsOf: place) == (try Self.clip))
    }

    @Test func somethingThatOnlyLooksLikeAMovieIsRefused() async throws {
        // An `ftyp` box and nothing a player can use.
        var fake = Data([0, 0, 0, 0x18]) + Data("ftypmp42".utf8)
        fake += Data(repeating: 0, count: 64)
        let temporary = FileManager.default.temporaryDirectory
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: temporary.path).filter { $0.hasPrefix("handed-") })
        await #expect(throws: FilePreview.Refused.self) { try await FilePreview.ready(fake, named: "clip.mp4", as: .video) }
        await #expect(throws: FilePreview.Refused.self) { try await FilePreview.ready(Data("<html></html>".utf8), named: "clip.mp4", as: .video) }
        await #expect(throws: FilePreview.Refused.self) { try await FilePreview.ready(Data("<svg/>".utf8), named: "beds.png", as: .picture) }
        // Nothing is left behind by a refusal (other tests' copies come and go meanwhile).
        let after = Set(try FileManager.default.contentsOfDirectory(atPath: temporary.path).filter { $0.hasPrefix("handed-") })
        for folder in after.subtracting(before) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: temporary.appendingPathComponent(folder).path)) ?? []
            #expect(!names.contains("clip.mp4"))
        }
    }

    @Test func aPictureIsNamedForWhatItHolds() {
        #expect(FilePreview.named("beds.jpg", as: .picture, Self.png) == "beds.png")
        #expect(FilePreview.named("beds.png", as: .picture, Self.png) == "beds.png")
        #expect(FilePreview.named("clip.mp4", as: .video, Self.png) == "clip.mp4")
    }

    @Test func aPictureIsWrittenAndLetGo() async throws {
        let place = try await FilePreview.ready(Self.png, named: "beds.png", as: .picture)
        #expect(FileManager.default.fileExists(atPath: place.path))
        FilePreview.letGo(place)
        #expect(!FileManager.default.fileExists(atPath: place.deletingLastPathComponent().path))
    }

    @Test func onlyItsOwnCopiesAreLetGo() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kept-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("beds.png")
        try Self.png.write(to: file)
        FilePreview.letGo(file)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }
}
