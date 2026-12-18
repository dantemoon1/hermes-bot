import AppKit
import HermesBotCore
import PretendGateway
import SwiftUI
import Testing
@testable import HermesBot

@MainActor
struct SpacesTests {
    @Test func cardsFillOneToThreeColumns() {
        #expect(SpacesPanel.columns(for: 310) == 1)
        #expect(SpacesPanel.columns(for: 675) == 1)
        #expect(SpacesPanel.columns(for: 676) == 2)
        #expect(SpacesPanel.columns(for: 1021) == 2)
        #expect(SpacesPanel.columns(for: 1022) == 3)
        #expect(SpacesPanel.columns(for: 1800) == 3)
    }

    @Test(.tags(.onScreen), .enabled(if: OnScreenTesting.enabled, OnScreenTesting.whySkipped))
    func cardsReleaseWebKitAndDetailIsInteractiveOnlyWhileActive() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        roster.isLookedAt = false
        await roster.load()
        let bookmark = try #require(roster.spacePanels.first)
        let previews = SpacePreviews()
        let window = OnScreenTesting.panel(width: 380, height: 640)
        defer { window.close() }

        func display(card: Bool, active: Bool) -> some View {
            ScrollView {
                SpacePage(roster: roster, panel: bookmark, previews: previews,
                          card: card, active: active, refresh: 0)
                    .id(card).frame(width: 360)
            }
            .environment(\.colorScheme, .light)
            .environment(\.scenePhase, .active)
        }

        func pages(_ view: NSView) -> [PageView] {
            if let page = view as? PageView { return [page] }
            return view.subviews.flatMap(pages)
        }

        let host = NSHostingView(rootView: display(card: true, active: true))
        window.contentView = host
        window.orderFrontRegardless()
        var key = SpacePreviews.Key(roster: ObjectIdentifier(roster), load: roster.loadCount,
                                    panel: bookmark, scheme: .light, width: 360, card: true)
        for _ in 0..<240 where previews.preview(key) == nil || !pages(host).isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        let preview = try #require(previews.preview(key))
        #expect(preview.image.size.height <= 280)
        #expect(pages(host).isEmpty)
        key = .init(roster: ObjectIdentifier(roster), load: roster.loadCount + 1,
                    panel: bookmark, scheme: .light, width: 360, card: true)
        #expect(previews.preview(key) == nil)

        host.rootView = display(card: false, active: true)
        for _ in 0..<240 where pages(host).first?.isLoading != false {
            try await Task.sleep(for: .milliseconds(25))
        }
        let detail = try #require(pages(host).first)
        #expect(try await detail.evaluateJavaScript("document.documentElement.dataset.spaceView") as? String == "detail")
        host.rootView = display(card: false, active: false)
        for _ in 0..<80 where !pages(host).isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        #expect(pages(host).isEmpty)
    }
}
