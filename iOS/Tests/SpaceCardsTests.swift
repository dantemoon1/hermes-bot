import HermesBotCore
import SwiftUI
import Testing
import UIKit
@testable import Hermes_Bot

@MainActor struct SpaceCardsTests {
    private func solidImage(width: Int = 20, height: Int = 20) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height))
        return renderer.image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    @Test func memoryAndDiskCacheSurviveBackgroundingAndColdLaunch() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "hermie-space-cache-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }

        let roster = RosterModel(gateway: ("https://demo.invalid", "sample"))
        let panel = try #require(SpacePanel(botID: "default", path: "week.html", title: "Week"))
        let key = SpacePreviews.Key(
            roster: ObjectIdentifier(roster),
            load: 1,
            panel: panel,
            width: 340,
            scheme: .dark,
            typeSize: .large
        )

        let cache = SpacePreviews(cacheDirectory: dir)
        cache.setScope("install-alpha")

        let doc = SpacePreviews.Document(key: key, html: "<h1>Week</h1>")
        cache.remember(doc)
        let preview = SpacePreviews.Preview(
            key: key,
            image: solidImage(),
            height: 180,
            clipped: false,
            documentID: doc.id
        )
        cache.save(preview)
        cache.flushDiskForTesting()

        // Background entry must NOT clear in-memory LRU (unlike NSCache on iOS).
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(cache.document(for: key)?.html == "<h1>Week</h1>")
        #expect(cache.preview(for: key)?.documentID == doc.id)

        // Real memory warning clears in-memory LRU, while disk restores seamlessly.
        cache.clearMemory()
        let restoredAfterWarning = try #require(cache.preview(for: key))
        #expect(restoredAfterWarning.documentID == doc.id)
        #expect(restoredAfterWarning.height == 180)

        // Fresh SpacePreviews instance (cold app launch) restores matching documentID + image from disk.
        let cold = SpacePreviews(cacheDirectory: dir)
        cold.setScope("install-alpha")
        let coldDoc = try #require(cold.document(for: key))
        let coldPreview = try #require(cold.preview(for: key))
        #expect(coldDoc.html == "<h1>Week</h1>")
        #expect(coldPreview.documentID == coldDoc.id)

        // Different gateway scope is completely isolated.
        let otherGateway = SpacePreviews(cacheDirectory: dir)
        otherGateway.setScope("install-beta")
        #expect(otherGateway.document(for: key) == nil)
        #expect(otherGateway.preview(for: key) == nil)

        // Mismatched scheme or width does not reuse wrong rendered pixels.
        let lightKey = SpacePreviews.Key(
            roster: ObjectIdentifier(roster),
            load: 1,
            panel: panel,
            width: 340,
            scheme: .light,
            typeSize: .large
        )
        #expect(cold.preview(for: lightKey) == nil)

        // Switching scope clears in-memory entries immediately and clearDisk removes persisted files.
        cold.setScope("install-beta")
        #expect(cold.document(for: key) == nil)
        #expect(cold.preview(for: key) == nil)
        cold.clearDisk(for: "install-alpha")
        cold.flushDiskForTesting()
        cold.setScope("install-alpha")
        #expect(cold.document(for: key) == nil)
        #expect(cold.preview(for: key) == nil)
    }
}
