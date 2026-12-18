import Foundation
import HermesBotCore
import Observation

/// A Shortcut can get here before the destination has loaded. Only that composer may
/// take the request, once, while visible. A busy composer consumes it without recording.
@MainActor @Observable
final class VoiceShortcut {
    static let shared = VoiceShortcut()
    private(set) var id: UUID?
    @ObservationIgnored private weak var owner: RosterModel?
    private var load: Int?
    private var target: String?
    private var deadline = ContinuousClock.now

    func request(_ key: String, in roster: RosterModel, now: ContinuousClock.Instant = .now) {
        owner = roster
        load = roster.loadCount
        target = key
        deadline = now + .seconds(15)
        id = UUID()
    }

    func cancel() {
        id = nil
        target = nil
        owner = nil
        load = nil
    }

    func take(_ key: String, in roster: RosterModel, now: ContinuousClock.Instant = .now) -> Bool {
        guard id != nil, owner === roster, target == key else { return false }
        defer { cancel() }
        return now < deadline && load == roster.loadCount
    }
}

/// Sliding far enough commits the gesture, even if the finger then drifts back.
enum VoicePress: Equatable {
    case holding, cancel, lock, review

    static func action(translation: CGSize, releasedAfter seconds: TimeInterval? = nil) -> Self {
        let left = -translation.width
        let up = -translation.height
        if left >= 90 && left >= up { return .cancel }
        if up >= 56 { return .lock }
        guard let seconds else { return .holding }
        return seconds < 0.35 ? .lock : .review
    }
}

/// The file lives through transcription, replay and, if explicitly attached, the
/// asynchronous read by the regular file picker. No recorded bytes in preferences.
final class VoiceClip: Sendable {
    private static let root: URL = {
        let directory = URL.temporaryDirectory.appending(path: "HermieVoice", directoryHint: .isDirectory)
        // Leftovers from a previous process that was killed during recording or review.
        try? FileManager.default.removeItem(at: directory)
        return directory
    }()

    let url: URL

    init() throws {
        let folder = Self.root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        url = folder.appending(path: "Voice message.m4a")
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    @MainActor
    func keepWhileReading(_ reading: @escaping @MainActor () -> Bool) {
        Task {
            let changes = Observations { reading() }
            for await pending in changes {
                if !pending { break }
            }
            withExtendedLifetime(self) {}
        }
    }
}
