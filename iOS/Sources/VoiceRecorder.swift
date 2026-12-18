import AVFAudio
import Foundation
import Observation

/// The microphone and the text under review belong to one conversation. In particular,
/// leaving the chat stops recording, but the review can wait just like a typed draft.
@MainActor @Observable
final class VoiceRecorder {
    private static var association: UInt8 = 0

    static func draft(for owner: AnyObject) -> VoiceRecorder {
        if let existing = objc_getAssociatedObject(owner, &association) as? VoiceRecorder { return existing }
        let voice = VoiceRecorder()
        objc_setAssociatedObject(owner, &association, voice, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return voice
    }

    enum Phase: Equatable {
        case idle, requesting, granted, held, locked, transcribing, review, denied, failed
    }

    private(set) var phase: Phase = .idle
    private(set) var duration: TimeInterval = 0
    private(set) var levels: [CGFloat] = []
    private(set) var playing = false
    private(set) var position: TimeInterval = 0
    private(set) var replayFailed = false
    private(set) var clip: VoiceClip?
    private(set) var transcription: String?
    var words = ""

    var recording: Bool { phase == .locked || phase == .held }
    var message: String { words.trimmingCharacters(in: .whitespacesAndNewlines) }
    var edited: Bool { !message.isEmpty && words != transcription }
    var needsText: Bool { phase == .review && (transcription ?? "").isEmpty }

    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var tick: Task<Void, Never>?
    @ObservationIgnored private var operation: Task<Void, Never>?
    private static weak var active: VoiceRecorder?
    private static let limit: TimeInterval = 300

    #if DEBUG
    var fixture = ProcessInfo.processInfo.arguments.contains("-HermieVoiceFixture")
    #else
    private let fixture = false
    #endif

    private(set) var fromShortcut = false

    func begin(held: Bool, fromShortcut: Bool = false) {
        guard phase == .idle else { return }
        self.fromShortcut = fromShortcut
        if fixture || AVAudioApplication.shared.recordPermission == .granted {
            start(held: held)
            return
        }
        guard AVAudioApplication.shared.recordPermission == .undetermined else {
            phase = .denied
            return
        }
        // A system sheet can cancel a touch and take the scene inactive. Continue
        // hands-free only if this composer is still in front upon returning.
        phase = .requesting
        operation = Task { [weak self] in
            let allowed = await AVAudioApplication.requestRecordPermission()
            guard !Task.isCancelled, self?.phase == .requesting else { return }
            self?.phase = allowed ? .granted : .denied
        }
    }

    func resumeAfterPermission() {
        guard phase == .granted else { return }
        start(held: false)
    }

    private func activate(_ category: AVAudioSession.Category) throws {
        Self.active?.interrupt()
        let session = AVAudioSession.sharedInstance()
        Self.active = self
        // Keep VoiceOver audible while the mic is live.
        let options: AVAudioSession.CategoryOptions = category == .playAndRecord ? [.defaultToSpeaker, .allowBluetoothHFP] : []
        try session.setCategory(category, mode: .default, options: options)
        try session.setActive(true)
    }

    private func releaseSession() {
        guard Self.active === self else { return }
        Self.active = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func start(held: Bool) {
        do {
            if !fixture {
                let file = try VoiceClip()
                clip = file
                try activate(.playAndRecord)
                let input = try AVAudioRecorder(url: file.url, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44_100,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 48_000
                ])
                input.isMeteringEnabled = true
                guard input.record(forDuration: Self.limit) else { throw CocoaError(.fileWriteUnknown) }
                recorder = input
            }
            phase = held ? .held : .locked
            monitor()
        } catch {
            discard()
            phase = .failed
        }
    }

    // Meter and playhead updates are local to the voice controls. Never synthesize
    // activity when the real microphone has stopped (for example after route loss).
    private func monitor() {
        tick?.cancel()
        tick = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self else { return }
                if recording {
                    if let recorder {
                        guard recorder.isRecording else { stop(); return }
                        duration = recorder.currentTime
                        recorder.updateMeters()
                        levels.append(CGFloat(max(0, min(1, 1 + recorder.averagePower(forChannel: 0) / 52))))
                    } else if fixture {
                        duration += 0.1
                        levels.append(0.15 + abs(sin(duration * 4.5) * cos(duration * 9)) * 0.85)
                    }
                    if duration >= Self.limit { stop(); return }
                } else if playing {
                    position = player?.currentTime ?? (position + 0.1)
                    if player?.isPlaying == false || position >= duration { endReplay(); return }
                } else { return }
            }
        }
    }

    func move(_ action: VoicePress) {
        guard phase == .held else { return }
        switch action {
        case .holding: break
        case .cancel: discard()
        case .lock: phase = .locked
        case .review: stop()
        }
    }

    func stop() {
        guard recording else { return }
        tick?.cancel()
        if let recorder {
            duration = max(duration, recorder.currentTime)
            recorder.stop()
            self.recorder = nil
            releaseSession()
        }
        guard duration >= 0.25 else { discard(); return }
        phase = .transcribing
        let wait = max(30, duration)
        operation = Task { [weak self, clip] in
            // If the speech service stalls, offer the same fallback as when there
            // is no installed model. A later result must never overwrite edits.
            let timeout = Task { [weak self] in
                try await Task.sleep(for: .seconds(wait))
                guard let self, phase == .transcribing, let clip, self.clip === clip else { return }
                operation?.cancel()
                phase = .review
            }
            defer { timeout.cancel() }
            let text: String?
            if let clip {
                text = try? await VoiceTranscription.text(for: clip)
            } else {
                #if DEBUG
                try? await Task.sleep(for: .milliseconds(400))
                text = "Compare the two places we saved and check which one is free next weekend."
                #else
                text = nil
                #endif
            }
            guard !Task.isCancelled, let self, phase == .transcribing else { return }
            transcription = text
            words = text ?? ""
            phase = .review
        }
    }

    func toggleReplay() {
        guard phase == .review || phase == .transcribing else { return }
        if playing { endReplay(); return }
        replayFailed = false
        do {
            if let clip {
                try activate(.playback)
                let audio = try AVAudioPlayer(contentsOf: clip.url)
                guard audio.play() else { throw CocoaError(.fileReadUnknown) }
                player = audio
            }
            playing = true
            monitor()
        } catch {
            endReplay()
            replayFailed = true
        }
    }

    private func endReplay() {
        tick?.cancel()
        player?.stop()
        player = nil
        position = 0
        playing = false
        releaseSession()
    }

    func interrupt() {
        if recording { stop() }
        if playing { endReplay() }
    }

    func leave() {
        interrupt()
        if phase == .requesting || phase == .granted { discard() }
    }

    func discard() {
        fromShortcut = false
        operation?.cancel()
        operation = nil
        recorder?.stop()
        recorder = nil
        endReplay()
        clip = nil
        duration = 0
        levels = []
        replayFailed = false
        transcription = nil
        words = ""
        phase = .idle
    }
}
