import HermesBotCore
import SwiftUI
import Testing
@testable import Hermes_Bot

@MainActor
struct SpacePreviewTests {
    @Test func gridAdaptsToTheSheetAndTypeSize() {
        #expect(SpaceGrid.columns(width: 402, count: 6, accessible: false) == 1)
        #expect(SpaceGrid.columns(width: 778, count: 4, accessible: false) == 2)
        #expect(SpaceGrid.columns(width: 778, count: 4, accessible: true) == 1)
        #expect(SpaceGrid.columns(width: 1140, count: 6, accessible: false) == 3)
        #expect(SpaceGrid.columns(width: 1140, count: 2, accessible: false) == 2)
        #expect(SpaceGrid.columns(width: 1140, count: 6, accessible: true) == 2)
    }

    @Test func onlyMatchingCardsCanReusePixelsAndHeight() throws {
        let previews = SpacePreviews()
        let owner = NSObject()
        let panel = try #require(SpacePanel(botID: "default", path: "/home/holidays.html", title: "Holidays"))
        func key(_ object: NSObject, load: Int = 1, width: CGFloat = 370,
                 scheme: ColorScheme = .light, size: DynamicTypeSize = .large) -> SpacePreviews.Key {
            .init(roster: ObjectIdentifier(object), load: load, panel: panel, width: width, scheme: scheme, typeSize: size)
        }
        let image = UIGraphicsImageRenderer(size: .init(width: 4, height: 4)).image { _ in }
        previews.save(.init(key: key(owner), image: image, height: 252, clipped: true))
        let saved = try #require(previews.preview(for: key(owner)))
        #expect(saved.height == 252 && saved.clipped)
        #expect(previews.preview(for: key(NSObject())) == nil)
        #expect(previews.preview(for: key(owner, load: 2)) == nil)
        #expect(previews.preview(for: key(owner, width: 620)) == nil)
        #expect(previews.preview(for: key(owner, scheme: .dark)) == nil)
        #expect(previews.preview(for: key(owner, size: .accessibility2)) == nil)
        let copy = SpacePreviews.Document(key: key(owner), html: "<h1>Holidays</h1>")
        previews.remember(copy)
        #expect(previews.document(for: key(owner, width: 900, scheme: .dark)) === copy)
        #expect(previews.document(for: key(NSObject())) == nil)
        #expect(previews.document(for: key(owner, load: 2)) == nil)
        previews.clear()
        #expect(previews.document(for: key(owner)) == nil)
        #expect(previews.preview(for: key(owner)) == nil)
    }
}
