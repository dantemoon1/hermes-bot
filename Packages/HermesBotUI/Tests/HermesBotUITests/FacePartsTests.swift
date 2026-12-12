import SwiftUI
import Testing
@testable import HermesBotUI

/// Each shape's own band of shade and comma of light sit where they were drawn to.
@Suite struct FacePartsTests {
    @Test func theBlobAndHermieKeepTheFirstOnes() {
        for shape in [AvatarShape.blob, .hermie] {
            #expect(FaceParts.crescent(for: shape) == FaceParts.crescent)
            #expect(FaceParts.highlight(for: shape) == FaceParts.highlight)
        }
        for shape in AvatarShape.crew where shape != .blob {
            #expect(FaceParts.crescent(for: shape) != FaceParts.crescent, "\(shape) has no crescent of its own")
            #expect(FaceParts.highlight(for: shape) != FaceParts.highlight, "\(shape) has no highlight of its own")
        }
    }

    /// The comma is wholly on the body and clear of the eyes; the band shades the body's
    /// bottom and leaves its top alone. Upright, so the parts and the body are unturned.
    @Test func partsSitOnTheirOwnShape() {
        let size = 100.0
        let box = CGRect(x: -size * 0.465, y: -size * 0.465, width: size * 0.93, height: size * 0.93)
        for shape in AvatarShape.allCases {
            let face = FaceDrawing(look: AvatarLook(shape: shape, color: .teal), pose: .upright, size: CGFloat(size), scheme: .light)
            let (solid, _) = face.solid(center: .zero)
            let body = solid.boundingRect

            let comma = AvatarSilhouette.fit(FaceParts.highlight(for: shape), in: box)
                .strokedPath(StrokeStyle(lineWidth: FaceParts.highlightWidth * size, lineCap: .round))
            let off = comma.subtracting(solid).boundingRect
            #expect(off.isEmpty || (off.width < 1 && off.height < 1), "\(shape)'s highlight leaves its body: \(off)")
            for eye in face.eyes(center: .zero) {
                #expect(comma.intersection(eye).boundingRect.isEmpty, "\(shape)'s highlight touches an eye")
            }

            let band = AvatarSilhouette.fit(FaceParts.crescent(for: shape), in: box).intersection(solid).boundingRect
            #expect(!band.isEmpty, "\(shape) has no shade")
            #expect(abs(band.maxY - body.maxY) < 1, "\(shape)'s shade doesn't reach its bottom")
            #expect(band.height > body.height * 0.1 && band.minY > body.midY - body.height * 0.1,
                    "\(shape)'s shade is \(band.height) deep from \(band.minY) on a body \(body)")
        }
    }
}
