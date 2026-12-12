import SwiftUI

/// Custom glyph for Bots mode: an outlined circle with two mouthless vertical capsule eyes
/// shifted slightly up-right and tilted, echoing `BotAvatar`'s resting gaze.
public struct BotsModeGlyph: View {
    var size: CGFloat
    var lineWidth: CGFloat

    public init(size: CGFloat = 14, lineWidth: CGFloat = 1.6) {
        self.size = size
        self.lineWidth = lineWidth
    }

    public var body: some View {
        let s = size / 16
        ZStack {
            Circle()
                .strokeBorder(lineWidth: lineWidth * s)
                .frame(width: (11 + lineWidth) * s, height: (11 + lineWidth) * s)
            HStack(spacing: max(0.8, 2.8 - lineWidth) * s) {
                Capsule()
                    .frame(width: lineWidth * s, height: (2.0 + lineWidth) * s)
                Capsule()
                    .frame(width: lineWidth * s, height: (2.0 + lineWidth) * s)
                    .offset(y: -0.2 * s)
            }
            .rotationEffect(.degrees(-10))
            .offset(x: 0.7 * s, y: -1.4 * s)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
