import AppKit
import SwiftUI
import Testing
import HermesBotUI
@testable import HermesBotCore
@testable import HermesBot
import PretendGateway

/// Settings, against the pretend gateway.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct SettingsTests {
    @Test func everyPageOpensAgainstAConnectedServer() async throws {
        let pretend = try await Pretend()
        let roster = RosterModel(gateway: (pretend.address, "demo"))
        await roster.load()
        #expect(roster.phase == .loaded)
        for page in SettingsPage.allCases {
            try await render(SettingsView(roster: roster, page: page, close: {}), named: page.rawValue)
        }
        withExtendedLifetime(pretend) {}
    }

    /// Lays the panel out off screen; with HERMIE_SETTINGS_RENDERS set, writes each page in
    /// both appearances to that folder.
    private func render(_ view: SettingsView, named name: String) async throws {
        _ = NSApplication.shared
        let folder = ProcessInfo.processInfo.environment["HERMIE_SETTINGS_RENDERS"]
        for scheme in folder == nil ? [ColorScheme.light] : [.light, .dark] {
            let content = view
                .padding(28)
                .background(scheme == .dark ? Color(white: 0.08) : Color(white: 0.82))
                .environment(\.colorScheme, scheme)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 660),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            // Long enough for the plugin list to arrive.
            try await Task.sleep(for: .milliseconds(600))
            host.layoutSubtreeIfNeeded()
            if let folder {
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(filePath: folder).appendingPathComponent(name + (scheme == .light ? ".png" : "-dark.png")))
            }
            window.contentView = nil
        }
    }
}
