import SwiftUI

/// A still for hosts that display images instead of running the avatar's animation.
/// Use the very same pose, shading and wings as the live face. In a single ink,
/// punched-out eyes let the background show through after the system tints it.
public struct AvatarPortrait: View {
    private let look: AvatarLook
    private let template: Bool
    private let outlineInk: Bool
    @Environment(\.colorScheme) private var scheme

    public init(_ look: AvatarLook, template: Bool = false, outlineInk: Bool = false) {
        self.look = look
        self.template = template
        self.outlineInk = outlineInk
    }

    public var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let face = FaceDrawing(look: look, pose: .resting, size: min(size.width, size.height) / 1.2, scheme: scheme)
            if template {
                face.drawBody(in: context, center: center)
                context.blendMode = .destinationOut
                for eye in face.eyes(center: center) { context.fill(eye, with: .color(.black)) }
            } else {
                // A picker may reuse one PNG on both black and white sheets.
                if outlineInk && look.color == .ink {
                    let (outline, edge) = face.solid(center: center)
                    context.stroke(outline, with: .color(.white.opacity(0.32)),
                                   style: StrokeStyle(lineWidth: edge + 2, lineJoin: .round))
                }
                face.draw(in: context, center: center)
            }
        }
        .accessibilityHidden(true)
    }
}
