import SwiftUI

/// Every colour the app's icons are drawn in, and nothing else: a change of the icons'
/// colours is an edit here. The tinted icon is greys, which the system reads by lightness.
public enum IconColors {
    // The light icon: cobalt Hermie on a pale tile.
    public static let lightTileTop: UInt32 = 0xFFFFFF
    public static let lightTileBottom: UInt32 = 0xE9EEF9
    public static let lightRim: UInt32 = 0x2457F5
    public static let lightRimOpacity = 0.14
    public static let lightBody: UInt32 = 0x2457F5
    public static let lightCrescent: UInt32 = 0x1A42C4
    public static let lightWings: UInt32 = 0x1639AD
    public static let lightEyes: UInt32 = 0xFFFFFF
    public static let lightRibs = 0.45
    public static let lightHighlight = 0.28

    // The dark icon: white Hermie on navy.
    public static let darkTileTop: UInt32 = 0x17224A
    public static let darkTileBottom: UInt32 = 0x0B1026
    public static let darkRim: UInt32 = 0x82A5FF
    public static let darkRimOpacity = 0.18
    public static let darkBody: UInt32 = 0xF6F8FF
    public static let darkCrescent: UInt32 = 0xDCE4FA
    public static let darkWings: UInt32 = 0x3B70FF
    public static let darkEyes: UInt32 = 0x111834
    public static let darkRibs = 0.45
    public static let darkHighlight = 0.6

    // The tinted icon: Hermie in greys on black, with black eyes. His body is a little short
    // of white, so the highlight on it still shows.
    public static let tintedTile = Color.black
    public static let tintedBody = 0.90
    public static let tintedCrescent = 0.74
    public static let tintedWings = 0.56
    public static let tintedEyes = Color.black
    public static let tintedRibs = 0.35
    public static let tintedHighlight = 0.55
    /// The Mac's Mono tile in the Dock, so black keeps its edge on a dark Dock (owner, 2026-12-11).
    public static let tintedRimWhite = 1.0
    public static let tintedRimOpacity = 0.14
}

/// The icon's three looks: winged Hermie on a pale tile, on a deep blue one, and the grey
/// one the system tints with the person's colour.
public enum IconLook: String, CaseIterable, Sendable {
    case light, dark, tinted

    public var tile: [Color] {
        switch self {
        case .light: [Color(hex: IconColors.lightTileTop), Color(hex: IconColors.lightTileBottom)]
        case .dark: [Color(hex: IconColors.darkTileTop), Color(hex: IconColors.darkTileBottom)]
        case .tinted: [IconColors.tintedTile, IconColors.tintedTile]
        }
    }

    public var rim: Color {
        switch self {
        case .light: Color(hex: IconColors.lightRim).opacity(IconColors.lightRimOpacity)
        case .dark: Color(hex: IconColors.darkRim).opacity(IconColors.darkRimOpacity)
        case .tinted: Color(white: IconColors.tintedRimWhite).opacity(IconColors.tintedRimOpacity)
        }
    }

    public var hermie: HermieArt.Colors {
        switch self {
        case .light:
            HermieArt.Colors(
                body: Color(hex: IconColors.lightBody), crescent: Color(hex: IconColors.lightCrescent),
                wings: Color(hex: IconColors.lightWings), eyes: Color(hex: IconColors.lightEyes),
                ribs: IconColors.lightRibs, highlight: IconColors.lightHighlight)
        case .dark:
            HermieArt.Colors(
                body: Color(hex: IconColors.darkBody), crescent: Color(hex: IconColors.darkCrescent),
                wings: Color(hex: IconColors.darkWings), eyes: Color(hex: IconColors.darkEyes),
                ribs: IconColors.darkRibs, highlight: IconColors.darkHighlight)
        case .tinted:
            HermieArt.Colors(
                body: Color(white: IconColors.tintedBody), crescent: Color(white: IconColors.tintedCrescent),
                wings: Color(white: IconColors.tintedWings), eyes: IconColors.tintedEyes,
                ribs: IconColors.tintedRibs, highlight: IconColors.tintedHighlight)
        }
    }
}

/// How much of the square Hermie's drawing box takes where he fills the icon: on the
/// iPhone's square and on the Mac's layered icon, which the system shapes itself.
public let hermieIconScale: CGFloat = 0.74

/// The Mac app's classic icon: Hermie on a tile with the margin and shadow macOS icons keep.
/// It is what a Mac older than the layered icons shows, and what the Dock shows of a chosen
/// look while the app runs.
public struct AppIconArt: View {
    /// The side of the whole image, in points.
    let side: CGFloat
    let look: IconLook

    public init(side: CGFloat, look: IconLook = .light) {
        self.side = side
        self.look = look
    }

    public var body: some View {
        let tile = side * 0.82
        let shape = RoundedRectangle(cornerRadius: tile * 0.225, style: .continuous)
        ZStack {
            shape
                .fill(LinearGradient(colors: look.tile, startPoint: .top, endPoint: .bottom))
                .overlay(shape.strokeBorder(look.rim, lineWidth: max(1, side / 200)))
                .frame(width: tile, height: tile)
                .shadow(color: .black.opacity(0.22), radius: side * 0.035, y: side * 0.035)
            HermieArt(look.hermie, scale: 0.62)
        }
        .frame(width: side, height: side)
    }
}

/// The iPhone app's icon: the same Hermie filling the square, which iOS rounds itself. No
/// transparency, as iOS asks. Shown rounded, it is also the picture of each choice of icon.
public struct PhoneIconArt: View {
    let side: CGFloat
    let look: IconLook

    public init(side: CGFloat, look: IconLook = .light) {
        self.side = side
        self.look = look
    }

    public var body: some View {
        ZStack {
            // No rim of its own: iOS rounds the square and edges it itself.
            Rectangle().fill(LinearGradient(colors: look.tile, startPoint: .top, endPoint: .bottom))
            HermieArt(look.hermie, scale: hermieIconScale)
        }
        .frame(width: side, height: side)
        .compositingGroup()
    }
}

/// Which icon this device shows: the one that follows the system's own icon style, or one
/// look whatever the style. Kept on the device; never on a bot.
public enum AppIconChoice: String, CaseIterable, Identifiable, Sendable {
    case automatic, light, dark, tinted

    /// Where it is kept on the device.
    public static let key = "appIcon"
    public var id: String { rawValue }

    /// The look chosen, or nil for the system's.
    public var look: IconLook? {
        switch self {
        case .automatic: nil
        case .light: .light
        case .dark: .dark
        case .tinted: .tinted
        }
    }

    /// The iPhone's alternate icon for it, in the asset catalog; nil is the app's own icon.
    public var alternateName: String? {
        switch self {
        case .automatic: nil
        case .light: "AppIcon-Light"
        case .dark: "AppIcon-Dark"
        case .tinted: "AppIcon-Tinted"
        }
    }

    public init(alternateName: String?) {
        self = Self.allCases.first { $0.alternateName == alternateName } ?? .automatic
    }
}

extension AppIconChoice {
    /// Under its tile in Settings.
    public var name: String {
        switch self {
        case .automatic: "System"
        case .light: "Light"
        case .dark: "Dark"
        // What it looks like, greys on black: the system tints it only where every icon is.
        case .tinted: "Mono"
        }
    }

    /// What VoiceOver says for its tile.
    public var spokenName: String { self == .automatic ? "Follow System" : name }

    /// The row's label in Settings.
    public static let label = "App icon"
}

/// The picture of a choice of icon in Settings: the icon itself, rounded; for the system's,
/// light on the left and dark on the right.
public struct AppIconChoiceArt: View {
    let choice: AppIconChoice
    let side: CGFloat
    let cornerRadius: CGFloat

    public init(_ choice: AppIconChoice, side: CGFloat, cornerRadius: CGFloat) {
        self.choice = choice
        self.side = side
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        ZStack {
            PhoneIconArt(side: side, look: choice.look ?? .light)
            if choice.look == nil {
                PhoneIconArt(side: side, look: .dark)
                    .mask(alignment: .trailing) { Rectangle().frame(width: side / 2) }
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}
