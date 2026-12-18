import SwiftUI

/// A bot's face: one of thirteen shapes, or winged Hermie, in one of eleven colours.
public struct AvatarLook: Sendable, Hashable, Codable {
    public var shape: AvatarShape
    public var color: AvatarColor

    public init(shape: AvatarShape, color: AvatarColor) {
        self.shape = shape
        self.color = color
    }

    /// The look of the main bot when none is saved for it: winged Hermie.
    public static let main = AvatarLook(shape: .hermie, color: .ink)

    /// A stable look for a bot that has none saved: the same name gets the same face on every
    /// device. The two lists below are fixed for that reason; a new shape or colour must not be
    /// added to them, or every unsaved bot would change face.
    public init(seed: String) {
        let shapes = AvatarShape.crew
        let colors: [AvatarColor] = [.brown, .red, .orange, .yellow, .green, .teal, .blue, .violet, .pink, .gray]
        let sum = seed.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        self.init(shape: shapes[sum % shapes.count], color: colors[(sum / shapes.count) % colors.count])
    }
}

public enum AvatarColor: String, CaseIterable, Sendable, Codable {
    case ink, brown, red, orange, yellow, green, teal, blue, violet, pink, gray

    /// Bright enamel. Ink is midnight navy in light mode and porcelain in dark, so it always
    /// stands out.
    public func fill(_ scheme: ColorScheme) -> Color { Color(hex: tones(scheme).fill) }

    /// The hard-edged band along the bottom of a face, 18% darker than its fill.
    public func crescentFill(_ scheme: ColorScheme) -> Color { Color(hex: tones(scheme).crescent) }

    /// Hermie's wings: Hermes Cobalt on ink, otherwise a darker shade of the colour.
    public func wingFill(_ scheme: ColorScheme) -> Color { Color(hex: tones(scheme).wing) }

    /// How strong the white comma of light at the top left is: stronger on the porcelain of
    /// ink in dark mode, where a faint one would not show.
    func highlightOpacity(_ scheme: ColorScheme) -> Double { self == .ink && scheme == .dark ? 0.6 : 0.26 }

    private func tones(_ scheme: ColorScheme) -> (fill: UInt32, crescent: UInt32, wing: UInt32) {
        let dark = scheme == .dark
        switch self {
        case .ink: return dark ? (0xF4F7FF, 0xDCE3F5, 0x4B7EFF) : (0x171E36, 0x101528, 0x2457F5)
        case .brown: return dark ? (0xAD784E, 0x8E6240, 0x875D3C) : (0x9E6B42, 0x815736, 0x7B5233)
        case .red: return dark ? (0xF25A5F, 0xC64A4E, 0xBD464A) : (0xE84A4F, 0xBE3C41, 0xB5383D)
        case .orange: return dark ? (0xF27938, 0xC6632E, 0xBD5E2B) : (0xEB6E2D, 0xC15A25, 0xB75522)
        case .yellow: return dark ? (0xF4AE36, 0xC88F2C, 0xBF882A) : (0xEDA226, 0xC2851F, 0xB97E1D)
        case .green: return dark ? (0x46C780, 0x39A369, 0x369B63) : (0x3BB873, 0x30975E, 0x2E8F59)
        case .teal: return dark ? (0x3ABDB0, 0x309B90, 0x2D9389) : (0x2EADA0, 0x268E83, 0x24877D)
        case .blue: return dark ? (0x4B7EFF, 0x3A66D6, 0x2F5CD1) : (0x2457F5, 0x1A42C4, 0x1639AD)
        case .violet: return dark ? (0x9772FA, 0x7C5ECD, 0x7558C4) : (0x855CF5, 0x6D4BC9, 0x6747BF)
        case .pink: return dark ? (0xF05B9A, 0xC54B7E, 0xBB4778) : (0xE6498B, 0xBD3C72, 0xB3386C)
        case .gray: return dark ? (0x8C92A1, 0x737884, 0x6D727E) : (0x7A7F8D, 0x646874, 0x5F636E)
        }
    }

    /// Light eyes on a light window and dark eyes on a dark one, whatever the body colour.
    public func eyes(_ scheme: ColorScheme) -> Color {
        Color(hex: scheme == .light ? 0xFFFFFF : 0x111420)
    }
}

extension AvatarLook {
    /// The eyes for this face: Hermie in ink has a navy of his own in dark mode.
    public func eyes(_ scheme: ColorScheme) -> Color {
        shape == .hermie && color == .ink && scheme == .dark ? Color(hex: 0x131930) : color.eyes(scheme)
    }
}

public enum AvatarShape: String, CaseIterable, Sendable, Codable {
    case blob, cloud, square, sparkle, clover, heart, flower, teardrop, tablet, wedge, house, star, hex
    /// The main bot's own: a plump head with two feathered wings.
    case hermie

    /// The thirteen shapes any bot may have, in the order a seed picks from. Fixed: a shape
    /// added here would change the face of every bot that has none saved. Hermie is not one.
    public static let crew: [AvatarShape] = [
        .blob, .cloud, .square, .sparkle, .clover, .heart, .flower, .teardrop, .tablet, .wedge, .house, .star, .hex,
    ]

    /// Whether a face of this shape has wings.
    public var hasWings: Bool { self == .hermie }

    /// Where the eyes rest, as a fraction of the avatar's size from its centre: up and to the
    /// right, by as much as the shape has body there.
    var eyeAnchor: CGSize {
        switch self {
        case .blob: CGSize(width: 0.17, height: -0.18)
        case .hermie: CGSize(width: 0.04, height: -0.03)
        case .cloud: CGSize(width: 0.13, height: -0.13)
        case .heart: CGSize(width: 0.16, height: -0.1)
        case .teardrop: CGSize(width: 0.12, height: -0.04)
        case .tablet: CGSize(width: 0.14, height: -0.12)
        case .wedge: CGSize(width: 0.04, height: -0.12)
        case .sparkle, .star: CGSize(width: 0.07, height: -0.04)
        default: CGSize(width: 0.09, height: -0.06)
        }
    }

    /// How far the face leans at rest, in degrees; negative is anticlockwise. Swinging the
    /// other way by this much stands it upright.
    var lean: Double { AvatarSilhouette.lean(of: self) }

    /// A round face is a ball, and the same from every side; the rest are flat, like a bar of
    /// soap, with a face on both sides. Hermie is a ball, and his wings go round with him.
    var isBall: Bool { self == .blob || self == .hermie }

    /// How far the eyes travel when they look at something, as a fraction of the avatar's
    /// size. Less on shapes with little room around the eyes.
    var eyeReach: CGFloat {
        switch self {
        case .wedge, .sparkle, .star: 0.06
        default: 0.12
        }
    }
}

/// The size and tilt of the eyes, as fractions of the avatar's size: plump capsules.
enum EyeMetrics {
    static let width: CGFloat = 0.092
    static let height: CGFloat = 0.195
    static let spacing: CGFloat = 0.085
    /// Anticlockwise, like the bodies.
    static let tilt: Double = -12

    /// Below this many points a face drops its fine lines (the highlight, the wings' ribs)
    /// and its eyes are a little wider, so it stays crisp.
    static let small: CGFloat = 22
    /// How much bigger the eyes are on a small face: 0.10 by 0.20, 0.18 apart.
    static func smallScale(width: Bool) -> CGFloat { width ? 0.1 / Self.width : 0.2 / Self.height }
    static let smallGap: CGFloat = 0.18

    /// The very top and bottom of each eye when the pair sits at `center` (a fraction of the
    /// avatar's size from its middle), for checking that eyes stay on the body.
    static func eyeTips(at center: CGSize, in rect: CGRect, tilt: Double = EyeMetrics.tilt) -> [CGPoint] {
        let size = min(rect.width, rect.height)
        let angle = tilt * .pi / 180
        let across = CGVector(dx: cos(angle), dy: sin(angle))
        let along = CGVector(dx: -sin(angle), dy: cos(angle))
        let anchor = center
        return [-1.0, 1.0].flatMap { side in
            [-1.0, 1.0].map { end in
                let offset = side * (width + spacing) / 2
                let reach = end * height / 2
                return CGPoint(
                    x: rect.midX + size * (anchor.width + across.dx * offset + along.dx * reach),
                    y: rect.midY + size * (anchor.height + across.dy * offset + along.dy * reach)
                )
            }
        }
    }
}

/// The outline of an avatar shape, drawn to fill the given rectangle.
public struct AvatarSilhouette: Shape {
    public let shape: AvatarShape

    public init(_ shape: AvatarShape) {
        self.shape = shape
    }

    public func path(in rect: CGRect) -> Path {
        // Shapes are described in a unit square from -1 to 1, y down, then tilted and fitted.
        let (unit, tilt) = Self.unitPaths[shape]!
        let scale = min(rect.width, rect.height) / 2
        let transform = CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .scaledBy(x: scale, y: scale)
            .rotated(by: tilt * .pi / 180)
        return unit.applying(transform)
    }

    /// Built once: the outlines never change and are drawn on every frame of an animation.
    /// How far a shape leans as it is drawn. Some carry it as a tilt; others have it in
    /// the angles they are drawn at, and that is read off here.
    /// How far a shape's outline is turned as it is drawn, in degrees.
    static func tilt(of shape: AvatarShape) -> Double { unitPaths[shape]!.tilt }

    static func lean(of shape: AvatarShape) -> Double {
        switch shape {
        // A point or bump at 240 degrees where straight up is 270.
        case .wedge, .teardrop: -30
        // Corners at 5 degrees where flat sides would have them at 30; leaves at 20 for 45.
        case .hex, .clover: -25
        // Petals and points 20 degrees round from upright.
        case .flower, .star: -20
        // Round: there is no lean to see, and no turn to make.
        case .blob: 0
        // Hermie's wings show the lean his round head would hide.
        case .hermie: -6
        default: unitPaths[shape]!.tilt
        }
    }

    private static let unitPaths: [AvatarShape: (Path, tilt: Double)] = Dictionary(
        uniqueKeysWithValues: AvatarShape.allCases.map { ($0, unitPath($0)) }
    )

    /// Every shape is plump and leans to the left. Angles are in degrees with 0 to the right
    /// and 90 down; a negative tilt is anticlockwise.
    private static func unitPath(_ shape: AvatarShape) -> (Path, tilt: Double) {
        switch shape {
        case .blob:
            (polar { _ in 0.88 }, 0)
        case .cloud:
            (circles([(-0.38, 0.12, 0.5), (0.36, 0.14, 0.52), (-0.1, -0.24, 0.54), (0.44, -0.14, 0.42), (0, 0.12, 0.46)]), -13)
        case .square:
            (polygon([(-0.72, -0.72), (0.72, -0.72), (0.72, 0.72), (-0.72, 0.72)], corner: 0.26), -25)
        case .sparkle:
            (polar { 0.6 + 0.36 * pow(abs(cos(2 * $0)), 1.5) }, -10)
        case .clover:
            (circles(ring(count: 4, distance: 0.48, radius: 0.44, firstAt: 20) + [(0, 0, 0.4)]), 0)
        case .heart:
            // A round pebble with a shallow dip on top and a blunt point below.
            (polar { angle in
                0.8 * (1 - 0.4 * bump(angle, at: 270, width: 20)) + 0.2 * bump(angle, at: 90, width: 26)
            }.applying(CGAffineTransform(scaleX: 1.08, y: 1)), -22)
        case .flower:
            (circles(ring(count: 6, distance: 0.52, radius: 0.38, firstAt: 10) + [(0, 0, 0.5)]), 0)
        case .teardrop:
            (polar { 0.74 + 0.22 * bump($0, at: 240, width: 24) }, 0)
        case .tablet:
            (Path(roundedRect: CGRect(x: -0.9, y: -0.62, width: 1.8, height: 1.24), cornerRadius: 0.58), -14)
        case .wedge:
            (polygon([125, 240, 355].map { point(at: $0, distance: 1.3) }, corner: 0.36), 0)
        case .house:
            (polygon([(-0.06, -0.92), (0.82, -0.34), (0.72, 0.8), (-0.72, 0.8), (-0.82, -0.3)], corner: 0.24), -25)
        case .star:
            (polar { 0.76 + 0.17 * cos(6 * ($0 - 10 * .pi / 180)) }, 0)
        case .hex:
            (polygon(stride(from: 5.0, to: 365, by: 60).map { point(at: $0, distance: 0.92) }, corner: 0.26), 0)
        case .hermie:
            (svg(FaceParts.hermie), -6)
        }
    }

    /// Fits a path drawn in the unit square into a rectangle as the outlines are fitted,
    /// turned by `tilt` degrees about its middle.
    static func fit(_ unit: Path, in rect: CGRect, tilt: Double = 0) -> Path {
        let scale = min(rect.width, rect.height) / 2
        return unit.applying(
            CGAffineTransform(translationX: rect.midX, y: rect.midY).scaledBy(x: scale, y: scale).rotated(by: tilt * .pi / 180))
    }

    /// A path written as SVG in a 100-point square (`M`, `L`, `Q`, `C` and `Z`, absolute),
    /// moved into the unit square from -1 to 1.
    static func svg(_ text: String) -> Path {
        var path = Path()
        var numbers: [Double] = []
        var command: Character = "M"
        func point(_ index: Int) -> CGPoint { CGPoint(x: (numbers[index] - 50) / 50, y: (numbers[index + 1] - 50) / 50) }
        func flush() {
            switch command {
            case "M": if numbers.count >= 2 { path.move(to: point(0)) }
            case "L": if numbers.count >= 2 { path.addLine(to: point(0)) }
            case "Q": if numbers.count >= 4 { path.addQuadCurve(to: point(2), control: point(0)) }
            case "C": if numbers.count >= 6 { path.addCurve(to: point(4), control1: point(0), control2: point(2)) }
            case "Z": path.closeSubpath()
            default: break
            }
            numbers = []
        }
        var word = ""
        for character in text + " " {
            if character.isLetter {
                if !word.isEmpty { numbers.append(Double(word) ?? 0); word = "" }
                flush()
                command = character
            } else if character == "," || character == " " {
                if !word.isEmpty { numbers.append(Double(word) ?? 0); word = "" }
            } else {
                word.append(character)
            }
        }
        flush()
        return path
    }

    private static func point(at degrees: Double, distance: Double) -> (Double, Double) {
        (distance * cos(degrees * .pi / 180), distance * sin(degrees * .pi / 180))
    }

    /// A smooth bump: 1 at the given angle, falling to 0 within a couple of widths either side.
    private static func bump(_ angle: Double, at degrees: Double, width: Double) -> Double {
        var distance = abs(angle * 180 / .pi - degrees).truncatingRemainder(dividingBy: 360)
        if distance > 180 { distance = 360 - distance }
        return exp(-pow(distance / width, 2))
    }

    /// Circles spaced evenly around the centre.
    private static func ring(count: Int, distance: Double, radius: Double, firstAt degrees: Double) -> [(Double, Double, Double)] {
        (0..<count).map { index in
            let (x, y) = point(at: degrees + 360 * Double(index) / Double(count), distance: distance)
            return (x, y, radius)
        }
    }

    /// A closed curve whose distance from the centre depends on the angle.
    private static func polar(_ radius: (Double) -> Double) -> Path {
        var path = Path()
        let steps = 240
        for step in 0..<steps {
            let angle = 2 * Double.pi * Double(step) / Double(steps)
            let point = CGPoint(x: radius(angle) * cos(angle), y: radius(angle) * sin(angle))
            if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }

    private static func polygon(_ corners: [(Double, Double)], corner radius: Double) -> Path {
        let points = corners.map { CGPoint(x: $0.0, y: $0.1) }
        var path = Path()
        let last = points[points.count - 1], first = points[0]
        path.move(to: CGPoint(x: (last.x + first.x) / 2, y: (last.y + first.y) / 2))
        for index in points.indices {
            path.addArc(tangent1End: points[index], tangent2End: points[(index + 1) % points.count], radius: radius)
        }
        path.closeSubpath()
        return path
    }

    private static func circles(_ circles: [(Double, Double, Double)]) -> Path {
        var path = Path()
        for (x, y, radius) in circles {
            path.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
        }
        return path
    }
}

/// The parts of a face drawn over and behind its body, in the unit square its outline is
/// drawn in (from -1 to 1, y down).
enum FaceParts {
    /// Hermie's body, in the drawing's box of 100.
    static let hermie = "M50,16 C73,16 88,31 88,53 C88,75 73,88 50,88 C27,88 12,75 12,53 C12,31 27,16 50,16 Z"
    /// The band of shade along the bottom, the blob's and Hermie's: cut to the body.
    static let crescent = AvatarSilhouette.svg("M0,71 Q50,86 100,67 L100,104 L0,104 Z")
    /// The comma of light at the top left, stroked.
    static let highlight = AvatarSilhouette.svg("M27,27 Q35,21 44,21")

    /// Each shape's own band of shade and comma of light (owner, 2026-12-11; Neon's
    /// placements): the band follows the shape's own bottom, about as deep on every shape,
    /// and the comma its own top-left curve, inside the outline and clear of the eyes, so no
    /// point or lobe is swallowed and no comma falls in a gap. The blob and Hermie keep the
    /// ones above.
    static func crescent(for shape: AvatarShape) -> Path { shading[shape]?.crescent ?? crescent }
    static func highlight(for shape: AvatarShape) -> Path { shading[shape]?.highlight ?? highlight }

    private static let shading: [AvatarShape: (crescent: Path, highlight: Path)] = Dictionary(
        uniqueKeysWithValues: AvatarShape.allCases.compactMap { shape in
            drawn(shape).map { (shape, (AvatarSilhouette.svg($0.crescent), AvatarSilhouette.svg($0.highlight))) }
        }
    )

    /// As SVG in the box of 100, upright: the face's lean turns them with it.
    private static func drawn(_ shape: AvatarShape) -> (crescent: String, highlight: String)? {
        switch shape {
        case .cloud: (crescent: "M-6,66 C18,75 36,74 48,72 C62,70 78,75 106,61 L106,110 L-6,110 Z",
                     highlight: "M28,31 Q34,22 44,20")
        case .square: (crescent: "M-6,75 Q48,79 106,69 L106,110 L-6,110 Z",
                     highlight: "M23,34 Q24,23 37,23")
        case .sparkle: (crescent: "M-6,60 C18,62 30,66 36,79 C42,89 58,89 64,78 C70,67 82,64 106,63 L106,110 L-6,110 Z",
                     highlight: "M39,27 Q41,16 51,14")
        case .clover: (crescent: "M-6,61 C12,76 36,81 50,74 C64,81 86,75 106,58 L106,110 L-6,110 Z",
                     highlight: "M21,32 Q23,21 35,20")
        case .heart: (crescent: "M-6,50 C14,68 36,89 50,89 C64,89 86,73 106,58 L106,114 L-6,114 Z",
                     highlight: "M20,38 Q22,26 34,25")
        case .flower: (crescent: "M-6,64 C14,73 27,74 35,78 C43,83 57,83 65,77 C74,72 86,70 106,59 L106,110 L-6,110 Z",
                     highlight: "M40,23 Q42,15 51,14")
        case .teardrop: (crescent: "M-6,52 Q50,85 106,62 L106,110 L-6,110 Z",
                     highlight: "M46,22 Q54,15 62,18")
        case .tablet: (crescent: "M-6,69 Q48,76 106,64 L106,110 L-6,110 Z",
                     highlight: "M22,35 Q29,28 42,27")
        case .wedge: (crescent: "M-6,68 Q48,74 106,63 L106,110 L-6,110 Z",
                     highlight: "M33,28 Q38,20 46,17")
        case .house: (crescent: "M-6,78 Q48,83 106,73 L106,110 L-6,110 Z",
                     highlight: "M26,33 Q34,25 45,19")
        case .star: (crescent: "M-6,65 C14,71 27,70 36,76 C44,85 56,85 64,75 C73,71 86,71 106,64 L106,110 L-6,110 Z",
                     highlight: "M43,24 Q45,15 53,15")
        case .hex: (crescent: "M-6,58 C18,69 38,83 50,83 C62,83 82,70 106,58 L106,110 L-6,110 Z",
                     highlight: "M25,30 Q35,23 46,18")
        case .blob, .hermie: nil
        }
    }
    /// How wide the highlight and the wings' ribs are drawn, as parts of the face's size.
    static let highlightWidth = 0.042
    static let ribWidth = 0.022

    /// Hermie's wings, left (-1) and right (1), with the rib on each, and the point each
    /// swings about.
    static func wing(_ side: Double) -> Path { side < 0 ? leftWing : rightWing }
    static func rib(_ side: Double) -> Path { side < 0 ? leftRib : rightRib }
    static func pivot(_ side: Double) -> CGPoint { CGPoint(x: 0.44 * side, y: -0.36) }

    private static let leftWing = AvatarSilhouette.svg("M21,39 C9,35 4,24 8,18 C11,14 16,17 17,19 C13,12 16,6 22,8 C29,10 34,19 37,27 Z")
    private static let rightWing = AvatarSilhouette.svg("M79,39 C91,35 96,24 92,18 C89,14 84,17 83,19 C87,12 84,6 78,8 C71,10 66,19 63,27 Z")
    private static let leftRib = AvatarSilhouette.svg("M23,28 C16,24 12,18 14,14")
    private static let rightRib = AvatarSilhouette.svg("M77,28 C84,24 88,18 86,14")
}
