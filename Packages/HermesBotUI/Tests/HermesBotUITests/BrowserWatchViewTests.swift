import Foundation
import HermesKit
import Testing
@testable import HermesBotUI

struct BrowserWatchViewTests {
    @Test func hostAndHeadingFormatting() {
        let withTitle = BrowserWatchSnapshot(
            state: .watching, display: .collapsed,
            origin: "https://shop.example:8443", title: "Checkout"
        )
        #expect(withTitle.isVisible)
        #expect(withTitle.hostLabel == "shop.example")
        #expect(withTitle.heading == "Checkout")
        #expect(withTitle.subtitle == "shop.example")

        let hostOnly = BrowserWatchSnapshot(
            state: .watching, display: .collapsed,
            origin: "https://shop.example", title: ""
        )
        #expect(hostOnly.heading == "shop.example")
        #expect(hostOnly.subtitle == nil)

        let controlling = BrowserWatchSnapshot(
            state: .taking, display: .fullScreen,
            origin: "https://shop.example", title: "Verify",
            canTakeControl: true, controlling: true
        )
        #expect(controlling.subtitle == "shop.example · In control")

        let idle = BrowserWatchSnapshot(state: .idle, display: .collapsed)
        #expect(!idle.isVisible)
        #expect(idle.heading == "Browser")
    }

    @Test func privacyAndAspectRatioBounds() {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let privateSnap = BrowserWatchSnapshot(
            state: .private, display: .inline, origin: "https://pay.example",
            jpegData: jpeg, viewportWidth: 1000, viewportHeight: 800
        )
        #expect(!privateSnap.isLiveFrame)
        #expect(privateSnap.subtitle == "Private step")
        #expect(privateSnap.aspectRatio == 1.25)

        let reconnecting = BrowserWatchSnapshot(
            state: .watching, display: .inline, jpegData: jpeg, isReconnecting: true
        )
        #expect(!reconnecting.isLiveFrame)
        #expect(reconnecting.subtitle == "Reconnecting…")

        let wide = BrowserWatchSnapshot(state: .watching, display: .inline, viewportWidth: 4000, viewportHeight: 200)
        #expect(wide.aspectRatio == 2.2)

        let tall = BrowserWatchSnapshot(state: .watching, display: .inline, viewportWidth: 100, viewportHeight: 2000)
        #expect(tall.aspectRatio == 0.6)
    }
}
