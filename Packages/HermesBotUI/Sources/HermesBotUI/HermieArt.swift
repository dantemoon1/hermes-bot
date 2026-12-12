import SwiftUI

/// Winged Hermie as the app's icon draws him: still, square to the viewer, in colours of
/// the icon's own rather than a face's. Fills the frame it is given, centred a little low.
public struct HermieArt: View {
    public struct Colors: Sendable {
        public var body: Color, crescent: Color, wings: Color, eyes: Color
        /// The ribs and the highlight are white at these.
        public var ribs: Double, highlight: Double

        public init(body: Color, crescent: Color, wings: Color, eyes: Color, ribs: Double, highlight: Double) {
            self.body = body
            self.crescent = crescent
            self.wings = wings
            self.eyes = eyes
            self.ribs = ribs
            self.highlight = highlight
        }
    }

    let colors: Colors
    /// How much of the frame's side the drawing's box of 100 takes.
    let scale: CGFloat

    public init(_ colors: Colors, scale: CGFloat) {
        self.colors = colors
        self.scale = scale
    }

    public var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            // The box of 100, centred at (0.50, 0.53) of the frame and leaning 6° back.
            var art = context
            art.translateBy(x: size.width / 2, y: size.height * 0.53)
            art.scaleBy(x: side * scale / 100, y: side * scale / 100)
            art.rotate(by: .degrees(-6))
            // The parts are kept in a unit square, -1 to 1; this is the box of 100 about its middle.
            let unit = CGAffineTransform(scaleX: 50, y: 50)
            func part(_ path: Path) -> Path { path.applying(unit) }
            let line = { (width: CGFloat) in StrokeStyle(lineWidth: width, lineCap: .round) }

            art.drawLayer { layer in
                for side in [-1.0, 1] {
                    let wing = part(FaceParts.wing(side))
                    layer.fill(wing, with: .color(colors.wings))
                    // Kept to the wing, so its tip never shows past the feathers.
                    layer.drawLayer { feathers in
                        feathers.clip(to: wing)
                        feathers.stroke(part(FaceParts.rib(side)), with: .color(.white.opacity(colors.ribs)), style: line(2.3))
                    }
                }
                let body = part(AvatarSilhouette.svg(FaceParts.hermie))
                layer.fill(body, with: .color(colors.body))
                layer.drawLayer { shaded in
                    shaded.clip(to: body)
                    shaded.fill(part(FaceParts.crescent), with: .color(colors.crescent))
                    shaded.stroke(part(AvatarSilhouette.svg("M27,28 Q35,22 44,22")), with: .color(.white.opacity(colors.highlight)), style: line(4.2))
                }
                // Two pills 9.5 by 20, about (54, 48) and tilted 10°.
                var eyes = Path()
                for x in [-14.0, 4.5] {
                    eyes.addRoundedRect(in: CGRect(x: x, y: -10, width: 9.5, height: 20), cornerSize: CGSize(width: 4.75, height: 4.75))
                }
                let placed = eyes.applying(CGAffineTransform(rotationAngle: -10 * .pi / 180).concatenating(CGAffineTransform(translationX: 4, y: -2)))
                layer.fill(placed, with: .color(colors.eyes))
            }
        }
    }
}
