import AppKit
import Foundation
import HermesBotUI
import Testing
@testable import HermesBot

/// The icons the app writes for itself: the Mac's layered one and the iPhone's sets.
@MainActor
struct AppIconTests {
    @Test func theLayeredIconHasItsDarkAndTintedForms() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).icon")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(AppIconWriter.writeLayered(to: folder))
        let document = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("icon.json"))) as? [String: Any])
        // A plain fill or image name would be shown in every appearance, so there are none.
        #expect(document["fill"] == nil)
        let fills = try #require(document["fill-specializations"] as? [[String: Any]])
        #expect(fills.map { $0["appearance"] as? String } == [nil, "dark", "tinted"])
        let groups = try #require(document["groups"] as? [[String: Any]])
        let layer = try #require((groups.first?["layers"] as? [[String: Any]])?.first)
        #expect(layer["image-name"] == nil)
        let images = try #require(layer["image-name-specializations"] as? [[String: Any]])
        #expect(images.map { $0["appearance"] as? String } == [nil, "dark", "tinted"])
        for image in images {
            let name = try #require(image["value"] as? String)
            let picture = try #require(NSImage(contentsOf: folder.appendingPathComponent("Assets").appendingPathComponent(name)))
            #expect(picture.representations.first?.pixelsWide == 1024)
        }
    }

    @Test func thePhoneHasAnIconForEveryChoice() throws {
        let catalog = FileManager.default.temporaryDirectory.appendingPathComponent("Assets-\(UUID().uuidString).xcassets")
        defer { try? FileManager.default.removeItem(at: catalog) }
        #expect(AppIconWriter.writePhone(catalog: catalog))
        for choice in AppIconChoice.allCases {
            let set = catalog.appendingPathComponent("\(choice.alternateName ?? "AppIcon").appiconset")
            let contents = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: set.appendingPathComponent("Contents.json"))) as? [String: Any])
            let images = try #require(contents["images"] as? [[String: Any]])
            // As it is, in dark, and tinted: every set takes the home screen's tint.
            #expect(images.count == 3)
            for image in images {
                let name = try #require(image["filename"] as? String)
                #expect(FileManager.default.fileExists(atPath: set.appendingPathComponent(name).path))
            }
            #expect(AppIconChoice(alternateName: choice.alternateName) == choice)
        }
    }
}
