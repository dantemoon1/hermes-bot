import SwiftUI

/// The coloured icon tile of a Settings page, as in the system's own Settings: the colour
/// says which page it is, the same on Mac, iPhone and iPad.
public struct SettingsTile: View {
    public enum Kind: Sendable {
        case server, devices, notifications, browser, plugins, wallet, appearance, about

        public var symbol: String {
            switch self {
            case .server: "server.rack"
            case .devices: "laptopcomputer.and.iphone"
            case .notifications: "bell.badge.fill"
            case .browser: "globe"
            case .plugins: "puzzlepiece.extension.fill"
            case .wallet: "wallet.bifold.fill"
            case .appearance: "circle.lefthalf.filled"
            case .about: "info.circle.fill"
            }
        }

        public var color: Color {
            switch self {
            case .server: Color(hex: 0x5B6B7F)
            case .devices: Color(hex: 0x2F7BF6)
            case .notifications: Color(hex: 0xFF3B30)
            case .browser: Color(hex: 0x0EA5E9)
            case .plugins: Color(hex: 0x8A5CF6)
            case .wallet: Color(hex: 0x2E9E5B)
            case .appearance: Color(hex: 0xE0A100)
            case .about: Color(hex: 0x7D7D7D)
            }
        }
    }

    let kind: Kind
    let side: CGFloat

    public init(_ kind: Kind, side: CGFloat = 29) {
        self.kind = kind
        self.side = side
    }

    public var body: some View {
        Image(systemName: kind.symbol)
            .font(.system(size: side * 0.52, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: side, height: side)
            .background(kind.color, in: RoundedRectangle(cornerRadius: side * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}
