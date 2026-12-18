import CoreGraphics
import Foundation
import Testing
@testable import HermesBotUI

struct ReplyMediaTests {
    @Test func pageSizeAndBounds() async throws {
        let output = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: output))
        var size = CGRect(x: 0, y: 0, width: 160, height: 100)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &size, nil))
        for _ in 1...2 {
            context.beginPDFPage(nil)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(size)
            context.endPDFPage()
        }
        context.closePDF()
        let pdf = output as Data
        let renderer = ReplyPDFRenderer.shared
        let second = await renderer.page(pdf, number: 2, size: 640)
        let page = try #require(second)
        #expect(page.count == 2)
        #expect(page.image.width == 640 && page.image.height == 400)
        let bytes = try #require(page.image.dataProvider?.data)
        // Artwork fills the page even when the thumbnail exceeds the paper size.
        #expect(CFDataGetBytePtr(bytes)[0] == 0)
        let absent = await renderer.page(pdf, number: 3, size: 640)
        let invalid = await renderer.page(Data("<html>".utf8), number: 1, size: 640)
        #expect(absent == nil && invalid == nil)
    }

    @Test func iconsNeverUseFileCredentialsOrLocalAddresses() async {
        for source in ["file:///a", "http://cdn.example.org", "https://a:b@cdn.example.org", "https://127.0.0.1/a",
                       "https://[::1]/a", "https://localhost", "https://a.local/x"] {
            #expect(LogoLoader.publicURL(source) == nil)
        }
        #expect(LogoLoader.publicURL("https://cdn.example.org/logo.png") != nil)
        let invalid = await LogoLoader.shared.image("data:image/png;base64,PGh0bWw+")
        #expect(invalid == nil)
    }
}
