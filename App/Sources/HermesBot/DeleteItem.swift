import AppKit
import SwiftUI

/// Delete in a row's menu, in red: a Mac menu draws a destructive item like any other
/// unless its words and symbol are given the colour themselves.
struct DeleteItem: View {
    var title = Self.titles[0]
    let action: () -> Void

    /// What such an item may be called.
    static let titles = ["Delete", "Remove"]

    var body: some View {
        Button(role: .destructive, action: action) {
            Label { Text(title).foregroundStyle(.red) } icon: { Image(nsImage: Self.trash(.systemRed)) }
        }
    }

    static func trash(_ color: NSColor) -> NSImage {
        let symbol = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [color]))
        symbol?.isTemplate = false
        return symbol ?? NSImage()
    }
}

/// Red cannot be read on the blue of the row the pointer is on, and words given a colour
/// keep it there, so while a menu is open its Delete is white when lit. A menu says nothing
/// of its own when another row is lit, so it is looked at.
@MainActor
enum LitDelete {
    private static var look: Timer?
    private static weak var item: NSMenuItem?
    private static var isLit = false

    static func start() {
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { note in
            nonisolated(unsafe) let menu = note.object as? NSMenu
            MainActor.assumeIsolated { if let menu { watch(menu) } }
        }
        NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { stop() }
        }
    }

    private static func watch(_ menu: NSMenu) {
        stop()
        // Ours, not another's of the same name: its symbol keeps its own colour.
        guard let delete = menu.items.first(where: { DeleteItem.titles.contains($0.title) && $0.image?.isTemplate == false }) else { return }
        nonisolated(unsafe) let (menu, item) = (menu, delete)
        let timer = Timer(timeInterval: 1 / 30, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = menu.highlightedItem === item
                guard now != isLit else { return }
                isLit = now
                paint(item, now ? .selectedMenuItemTextColor : .systemRed)
            }
        }
        look = timer
        Self.item = delete
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func stop() {
        look?.invalidate()
        look = nil
        // The menu may be shown again.
        if isLit, let item { paint(item, .systemRed) }
        isLit = false
    }

    private static func paint(_ item: NSMenuItem, _ color: NSColor) {
        let title = NSMutableAttributedString(attributedString: item.attributedTitle ?? NSAttributedString(string: item.title))
        title.addAttribute(.foregroundColor, value: color, range: NSRange(location: 0, length: title.length))
        item.attributedTitle = title
        item.image = DeleteItem.trash(color)
    }
}
