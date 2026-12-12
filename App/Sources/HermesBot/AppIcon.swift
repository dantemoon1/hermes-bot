import AppKit
import HermesBotUI
import SwiftUI

// The icons' art and colours are in HermesBotUI (`AppIconArt.swift`, `IconColors`), so the
// iPhone app draws the same ones for its choice of icon.

enum AppIconWriter {
    /// Writes the iPhone app's icons into its asset catalog: `AppIcon`, which follows the
    /// home screen (light, dark or tinted), and one set for each look a person may choose
    /// instead (`AppIconChoice.alternateName`), each still tinted where the home screen is.
    /// One 1024-pixel PNG with no alpha for each look a set shows.
    @MainActor
    static func writePhone(catalog: URL) -> Bool {
        // The looks each set shows: as it is, in dark, and tinted.
        let sets: [(name: String, any: IconLook, dark: IconLook, tinted: IconLook)] = [
            ("AppIcon", .light, .dark, .tinted),
            (AppIconChoice.light.alternateName!, .light, .light, .tinted),
            (AppIconChoice.dark.alternateName!, .dark, .dark, .tinted),
            (AppIconChoice.tinted.alternateName!, .tinted, .tinted, .tinted),
        ]
        do {
            var drawn: [IconLook: Data] = [:]
            for look in IconLook.allCases {
                let renderer = ImageRenderer(content: PhoneIconArt(side: 1024, look: look))
                renderer.scale = 1
                renderer.isOpaque = true
                guard let image = renderer.cgImage,
                      let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                else { return false }
                drawn[look] = png
            }
            for set in sets {
                let folder = catalog.appendingPathComponent("\(set.name).appiconset")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                // Only what the set uses, so nothing is left from an earlier writing.
                for old in try FileManager.default.contentsOfDirectory(atPath: folder.path) where old.hasSuffix(".png") {
                    try FileManager.default.removeItem(at: folder.appendingPathComponent(old))
                }
                func file(_ look: IconLook) -> String { look == .light ? "icon.png" : "icon-\(look.rawValue).png" }
                for look in Set([set.any, set.dark, set.tinted]) {
                    try drawn[look]!.write(to: folder.appendingPathComponent(file(look)))
                }
                func image(_ look: IconLook, _ appearance: String?) -> [String: Any] {
                    var entry: [String: Any] = ["filename": file(look), "idiom": "universal", "platform": "ios", "size": "1024x1024"]
                    if let appearance { entry["appearances"] = [["appearance": "luminosity", "value": appearance]] }
                    return entry
                }
                let contents: [String: Any] = [
                    "images": [image(set.any, nil), image(set.dark, "dark"), image(set.tinted, "tinted")],
                    "info": ["author": "xcode", "version": 1],
                ]
                let json = try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
                try json.write(to: folder.appendingPathComponent("Contents.json"))
            }
            return true
        } catch {
            return false
        }
    }

    /// Writes the Mac's layered icon, an Icon Composer document (`AppIcon.icon`), for
    /// `actool` to compile into the app's asset catalog: the tile as the icon's fill and
    /// Hermie as its one layer, each in the light, dark and tinted looks, so macOS shows
    /// the one that goes with the icon style the person chose for every app.
    @MainActor
    static func writeLayered(to folder: URL) -> Bool {
        do {
            let assets = folder.appendingPathComponent("Assets")
            try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
            for look in IconLook.allCases {
                let renderer = ImageRenderer(content: HermieArt(look.hermie, scale: hermieIconScale).frame(width: 1024, height: 1024))
                renderer.scale = 1
                guard let image = renderer.cgImage,
                      let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                else { return false }
                try png.write(to: assets.appendingPathComponent(layerName(look)))
            }
            let json = try JSONSerialization.data(withJSONObject: layeredDocument, options: [.prettyPrinted, .sortedKeys])
            try json.write(to: folder.appendingPathComponent("icon.json"))
            return true
        } catch {
            return false
        }
    }

    static func layerName(_ look: IconLook) -> String { "hermie-\(look.rawValue).png" }

    /// The document's `icon.json`, in Icon Composer's own terms: a fill and a layer, each
    /// with its dark and tinted forms. A specialization naming no appearance is the one
    /// every other appearance falls back to; it goes first, and the plain `fill` and
    /// `image-name` are left out, since a document that has them shows them in every
    /// appearance (seen with Icon Composer's `ictool`).
    static var layeredDocument: [String: Any] {
        func tile(_ top: UInt32, _ bottom: UInt32) -> [String: Any] {
            ["linear-gradient": [colour(top), colour(bottom)],
             "orientation": ["start": ["x": 0.5, "y": 0.0], "stop": ["x": 0.5, "y": 1.0]]]
        }
        return [
            "fill-specializations": [
                ["value": tile(IconColors.lightTileTop, IconColors.lightTileBottom)],
                ["appearance": "dark", "value": tile(IconColors.darkTileTop, IconColors.darkTileBottom)],
                // Written as Icon Composer writes it, but the Mac draws its own ground when it
                // tints, so `tintedTile` changes only the phone's Mono icon.
                ["appearance": "tinted", "value": ["solid": colour(IconColors.tintedTile)]],
            ],
            "groups": [[
                "layers": [[
                    "name": "Hermie",
                    "image-name-specializations": [
                        ["value": layerName(.light)],
                        ["appearance": "dark", "value": layerName(.dark)],
                        ["appearance": "tinted", "value": layerName(.tinted)],
                    ],
                    // He keeps the shading he is drawn with, rather than the system's glass.
                    "glass": false,
                ]],
                "shadow": ["kind": "neutral", "opacity": 0.5],
                "translucency": ["enabled": false, "value": 0.5],
                "specular": false,
            ]],
            "supported-platforms": ["squares": ["macOS"]],
        ]
    }

    /// A colour as an Icon Composer document writes one.
    private static func colour(_ hex: UInt32) -> String { colour(Color(hex: hex)) }

    private static func colour(_ color: Color) -> String {
        let rgb = NSColor(color).usingColorSpace(.sRGB) ?? .black
        let parts = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent].map { String(format: "%.5f", Double($0)) }
        return "srgb:" + parts.joined(separator: ",")
    }

    /// Writes the icon as an `.iconset` folder, for `iconutil` to turn into an `.icns`.
    /// Returns false if any size could not be written.
    @MainActor
    static func write(to folder: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for points in [16, 32, 128, 256, 512] {
                for scale in [1, 2] {
                    let pixels = points * scale
                    let renderer = ImageRenderer(content: AppIconArt(side: CGFloat(pixels), look: .light))
                    renderer.scale = 1
                    guard let image = renderer.cgImage else { return false }
                    let bitmap = NSBitmapImageRep(cgImage: image)
                    guard let png = bitmap.representation(using: .png, properties: [:]) else { return false }
                    let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
                    try png.write(to: folder.appendingPathComponent(name))
                }
            }
            return true
        } catch {
            return false
        }
    }
}
