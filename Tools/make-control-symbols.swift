// From the repo root on macOS, compile alongside the app's drawing code for its eye and wing geometry.
// swiftc Tools/make-control-symbols.swift Packages/HermesBotUI/Sources/HermesBotUI/{AvatarLook,Theme}.swift -o /tmp/make-control-symbols
// /tmp/make-control-symbols
// For a hardware check, regenerate the project and add -D HERMIE_CUSTOM_CONTROL_SYMBOLS
// to OTHER_SWIFT_FLAGS. Verify Open and Talk in Control Center and on the Lock Screen.
// Keep the generated catalog out of distribution until both hosts render the symbols.
import SwiftUI

@main
struct ControlSymbols {
    static func main() throws {
        let catalog = URL(filePath: "iOS/Activity/ControlSymbols.xcassets", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: true)
        try #"{"info":{"author":"xcode","version":1}}"#.write(
            to: catalog.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
        for shape in AvatarShape.allCases {
            for talk in [false, true] {
                let name = (talk ? "Talk-" : "Open-") + shape.rawValue
                let folder = catalog.appending(path: "\(name).symbolset")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let contents = """
                {
                  "info": { "author": "xcode", "version": 1 },
                  "symbols": [{ "filename": "\(name).svg", "idiom": "universal" }]
                }

                """
                try contents.write(to: folder.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
                try symbol(shape, talk: talk).write(to: folder.appending(path: "\(name).svg"), atomically: true, encoding: .utf8)
            }
        }
    }

    static func face(_ shape: AvatarShape, talk: Bool) -> Path {
        let box = CGRect(x: 3, y: talk ? 6 : 5, width: 100, height: 100)
        // Merge overlapping petals before punching out the eyes.
        var body = AvatarSilhouette(shape).path(in: box).normalized(eoFill: false)
        if shape.hasWings {
            for side in [-1.0, 1.0] {
                body = body.union(AvatarSilhouette.fit(FaceParts.wing(side), in: box, tilt: shape.lean))
            }
        }

        // The control study uses larger eyes than a full-colour avatar.
        var anchor = shape.eyeAnchor
        if shape == .wedge { anchor.height = -0.13 }
        // Keep the larger right eye clear of the round face's outer edge.
        if shape == .blob { anchor = CGSize(width: 0.14, height: -0.15) }
        let place = CGAffineTransform(translationX: box.midX + 100 * anchor.width,
                                      y: box.midY + 100 * anchor.height)
            .rotated(by: EyeMetrics.tilt * .pi / 180)
        for x: CGFloat in [-17, 5] {
            let eye = Path(roundedRect: CGRect(x: x, y: -12, width: 12, height: 24), cornerRadius: 6, style: .circular)
            body = body.subtracting(eye.applying(place))
        }
        guard talk else { return body }

        let notch = Path(roundedRect: CGRect(x: 79, y: 62, width: 58, height: 77), cornerRadius: 28, style: .circular)
        var stand = Path()
        stand.move(to: CGPoint(x: 90, y: 91))
        stand.addLine(to: CGPoint(x: 90, y: 94))
        stand.addArc(center: CGPoint(x: 108, y: 94), radius: 18, startAngle: .degrees(180), endAngle: .zero, clockwise: true)
        stand.addLine(to: CGPoint(x: 126, y: 91))
        stand.move(to: CGPoint(x: 108, y: 113))
        stand.addLine(to: CGPoint(x: 108, y: 125))
        stand.move(to: CGPoint(x: 98, y: 125))
        stand.addLine(to: CGPoint(x: 118, y: 125))
        let mic = Path(roundedRect: CGRect(x: 98, y: 72, width: 20, height: 31), cornerRadius: 10, style: .circular)
        let stroke = stand.strokedPath(StrokeStyle(lineWidth: 7, lineCap: .round))
        return body.subtracting(notch).union(mic).union(stroke)
    }

    // Center each silhouette between the cap line and baseline of the Regular-M master.
    static func symbol(_ shape: AvatarShape, talk: Bool) -> String {
        let art = face(shape, talk: talk)
        let bounds = art.boundingRect
        let scale = min(96 / bounds.width, 70 / bounds.height)
        let transform = CGAffineTransform(translationX: 55, y: -35)
            .scaledBy(x: scale, y: scale)
            .translatedBy(x: -bounds.midX, y: -bounds.midY)
        let outline = art.applying(transform)
        return """
        <svg xmlns="http://www.w3.org/2000/svg" width="3300" height="2200" viewBox="0 0 3300 2200">
          <g id="Notes"><text id="template-version" x="0" y="0">Template v.1.0</text></g>
          <g id="Guides">
            <line id="Baseline-S" x1="0" y1="620" x2="3300" y2="620"/>
            <line id="Capline-S" x1="0" y1="550" x2="3300" y2="550"/>
            <line id="Baseline-M" x1="0" y1="1120" x2="3300" y2="1120"/>
            <line id="Capline-M" x1="0" y1="1050" x2="3300" y2="1050"/>
            <line id="Baseline-L" x1="0" y1="1620" x2="3300" y2="1620"/>
            <line id="Capline-L" x1="0" y1="1550" x2="3300" y2="1550"/>
            <line id="left-margin-Regular-M" x1="1400" y1="1000" x2="1400" y2="1200"/>
            <line id="right-margin-Regular-M" x1="1510" y1="1000" x2="1510" y2="1200"/>
          </g>
          <g id="Symbols">
            <g id="Regular-M" transform="translate(1400 1120)">
              <path d="\(svgPath(outline))"/>
            </g>
          </g>
        </svg>

        """
    }

    static func svgPath(_ path: Path) -> String {
        func point(_ p: CGPoint) -> String { String(format: "%.2f %.2f", p.x, p.y) }
        var d = ""
        path.forEach { element in
            switch element {
            case .move(let p): d += "M\(point(p))"
            case .line(let p): d += "L\(point(p))"
            case .quadCurve(let p, let c): d += "Q\(point(c)) \(point(p))"
            case .curve(let p, let c, let e): d += "C\(point(c)) \(point(e)) \(point(p))"
            case .closeSubpath: d += "Z"
            }
        }
        return d
    }
}
