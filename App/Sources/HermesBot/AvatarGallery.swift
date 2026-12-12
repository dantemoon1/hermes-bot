import HermesBotUI
import SwiftUI

/// Every shape and colour, for checking the avatar art. Opened with `--avatars`.
struct AvatarGallery: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 28) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(70)), count: 5), spacing: 18) {
                ForEach(AvatarShape.allCases, id: \.self) { shape in
                    BotAvatar(AvatarLook(shape: shape, color: .green), size: 56)
                }
            }
            HStack(spacing: 14) {
                ForEach(Array(zip(AvatarShape.allCases, AvatarColor.allCases)), id: \.1) { shape, color in
                    BotAvatar(
                        AvatarLook(shape: shape, color: color),
                        size: 40,
                        isWorking: CommandLine.arguments.contains("--working")
                    )
                }
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme(scheme).surface)
        .avatarsFollowPointer()
        .ignoresSafeArea()
    }
}

/// Writes what a working face does as strips of frames, for looking at closely.
@MainActor
enum FaceWriter {
    static func write(to folder: URL) -> Bool {
        let looks = [
            AvatarLook(shape: .clover, color: .orange), AvatarLook(shape: .hex, color: .gray), AvatarLook(shape: .house, color: .teal),
            AvatarLook(shape: .star, color: .violet), AvatarLook.main,
        ]
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for dark in [false, true] {
                for look in looks {
                    for sample in FaceSample.all {
                        let slow = ["done", "writing", "muse", "rock", "peer"].contains(sample.name)
                        let name = "\(sample.name)-\(look.shape.rawValue)-\(dark ? "dark" : "light").png"
                        try draw(FaceStrip(sample, look: look, rate: slow ? 12 : 30), dark, folder.appending(path: name))
                    }
                }
            }
            try draw(FaceStrip(.minute, look: looks[2], rate: 10, columns: 30, size: 32), true, folder.appending(path: "minute-house-dark.png"))
            for dark in [false, true] {
                try draw(RestingSheet(), dark, folder.appending(path: "resting-\(dark ? "dark" : "light").png"))
                try draw(LargeFaces(), dark, folder.appending(path: "large-\(dark ? "dark" : "light").png"))
            }
            return true
        } catch {
            return false
        }
    }

    private static func draw(_ view: some View, _ dark: Bool, _ file: URL) throws {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, dark ? .dark : .light))
        renderer.scale = 2
        guard let image = renderer.cgImage, let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: file)
    }
}

/// Every shape at rest and upright, in each colour and at the sizes the app draws them.
private struct RestingSheet: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let colors = AvatarColor.allCases
        VStack(alignment: .leading, spacing: 10) {
            ForEach([false, true], id: \.self) { upright in
                HStack(spacing: 10) {
                    ForEach(Array(AvatarShape.allCases.enumerated()), id: \.offset) { index, shape in
                        BotAvatar(AvatarLook(shape: shape, color: colors[(index + 1) % colors.count]), size: 56)
                            .avatarsStandUpright(upright)
                    }
                }
            }
            ForEach([48, 34, 24, 20, 16] as [CGFloat], id: \.self) { size in
                HStack(spacing: size * 0.4) {
                    ForEach(colors, id: \.self) { color in
                        BotAvatar(AvatarLook(shape: .hermie, color: color), size: size)
                    }
                    ForEach(AvatarShape.crew, id: \.self) { shape in
                        BotAvatar(AvatarLook(shape: shape, color: .green), size: size)
                    }
                }
            }
        }
        .padding(24)
        .background(Theme(scheme).canvas)
    }
}

/// Hermie and a crew face, large, at rest and upright.
private struct LargeFaces: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 24) {
            ForEach([false, true], id: \.self) { upright in
                BotAvatar(.main, size: 128).avatarsStandUpright(upright)
            }
            BotAvatar(AvatarLook(shape: .hermie, color: .green), size: 128)
            BotAvatar(AvatarLook(shape: .clover, color: .green), size: 128)
        }
        .padding(30)
        .background(Theme(scheme).canvas)
    }
}
