import AVFAudio
import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// The regular composer always wins if a decision, a returning draft or a turn
/// needs its controls. The voice review waits for the same empty composer.
struct VoiceComposer<Content: View>: View {
    let voice: VoiceRecorder
    let key: String
    let roster: RosterModel
    let available: () -> Bool
    let typing: Bool
    let send: (String, @escaping @MainActor () -> Void) -> Bool
    @State private var offerAccess = false
    @State private var guide: ShareRecipient?
    @State private var guideVisible = false
    @AppStorage(QuickAccessGuide.seenKey) private var seenAccess = false
    let keep: (String) -> Void
    let canAttach: Bool
    let attach: (VoiceClip) -> Void
    @ViewBuilder let content: () -> Content

    @Environment(\.colorScheme) private var scheme
    @Environment(\.isCovered) private var covered
    @Environment(DetailsAsk.self) private var asks
    @Environment(\.scenePhase) private var scene
    @Environment(\.appearsActive) private var active
    @Environment(\.isEnabled) private var enabled
    @Environment(\.openURL) private var openURL

    private var inFront: Bool {
        enabled && !covered && !guideVisible && active && scene == .active && roster.isLookedAt
    }

    var body: some View {
        let theme = Theme(scheme)
        let ready = available()
        // The gesture must outlive the text field it replaces, even as the keyboard
        // goes away. Track it in global coordinates on the same trailing overlay.
        VStack(spacing: 8) {
            if offerAccess, !seenAccess, ready, inFront, !typing, voice.phase == .idle,
               let recipient = ShareBridge.shared.directory?.recipients.first(where: { $0.id == key }) {
                QuickAccessTip(recipient: recipient, open: {
                    guideVisible = true
                    guide = recipient
                }, close: { seenAccess = true })
                .onDisappear { seenAccess = true }
            }
            recordingBox(theme, ready: ready)
        }
        // Someone may try their new control while the instructions are up.
        // Only the uncovered composer can take the recording request.
        .sheet(item: $guide, onDismiss: { guideVisible = false }) { QuickAccessGuide(recipient: $0) }
        .onChange(of: VoiceShortcut.shared.id) { _, request in
            if request != nil { guide = nil }
        }
        .onChange(of: PhoneNotifications.shared.tapped) { _, target in
            if target != nil { guide = nil }
        }
        .onChange(of: guideVisible) { asks.voiceGuideOpen = guideVisible }
        .onDisappear {
            if guideVisible { asks.voiceGuideOpen = false }
            offerAccess = false
        }
    }

    private func recordingBox(_ theme: Theme, ready: Bool) -> some View {
        let shortcut = VoiceShortcut.shared
        return ZStack(alignment: .bottomTrailing) {
            if ready, voice.phase != .idle {
                controls(theme)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .floating(in: RoundedRectangle(cornerRadius: 24, style: .continuous), theme: theme, glass: true, interactive: false)
            } else {
                content()
            }
            if ready, voice.phase == .idle || voice.phase == .held {
                VoiceTouch(voice: voice, canRecord: inFront)
            }
        }
        .onChange(of: inFront ? shortcut.id : nil, initial: true) { _, request in
            guard request != nil, shortcut.take(key, in: roster), available() else { return }
            voice.begin(held: false, fromShortcut: true)
        }
        .onChange(of: inFront && ready && voice.phase == .granted, initial: true) {
            if inFront && available() { voice.resumeAfterPermission() }
        }
        .onChange(of: inFront && ready) {
            if !inFront || !available() { voice.interrupt() }
        }
        .onChange(of: scene) { if scene == .background { voice.leave() } }
        .onChange(of: ready && !covered) { if !ready || covered { voice.leave() } }
        .onDisappear { voice.leave() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification).receive(on: RunLoop.main)) { _ in voice.interrupt() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification).receive(on: RunLoop.main)) { _ in voice.interrupt() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification).receive(on: RunLoop.main)) { event in
            if event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                voice.interrupt()
            }
        }
    }

    @ViewBuilder
    private func controls(_ theme: Theme) -> some View {
        switch voice.phase {
        case .idle: EmptyView()
        case .requesting, .granted:
            HStack {
                ProgressView()
                Text("Waiting for microphone…").font(.subheadline)
                Spacer()
                icon("xmark", "Cancel", action: voice.discard)
            }.padding(.leading, 16)
        case .failed, .denied:
            HStack {
                Text(voice.phase == .denied ? "Allow microphone access in Settings." : "Couldn’t start recording.")
                    .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if voice.phase == .denied, let url = URL(string: UIApplication.openSettingsURLString) {
                    Button("Settings") { voice.discard(); openURL(url) }
                        .font(.subheadline.weight(.medium))
                }
                icon("xmark", "Dismiss", action: voice.discard)
            }.padding(.leading, 16).padding(.vertical, 4)
        case .held, .locked:
            recording(theme)
        case .transcribing, .review:
            review(theme)
        }
    }

    private func recording(_ theme: Theme) -> some View {
        let held = voice.phase == .held
        return HStack(spacing: 6) {
            if !held { icon("trash", "Cancel recording", action: voice.discard) }
            HStack(spacing: 6) {
                Circle().fill(.red).frame(width: 8, height: 8)
                Text(time(voice.duration)).monospacedDigit()
            }
            .font(.system(size: 16, weight: .medium))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Recording, \(time(voice.duration))")
            if held {
                Spacer(minLength: 0)
                Label("Cancel", systemImage: "chevron.left")
                Spacer(minLength: 0)
                HStack(spacing: 2) {
                    Image(systemName: "arrow.up")
                    Image(systemName: "lock.fill")
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Slide up to lock")
                VoiceMicrophone(theme: theme, held: true)
            } else {
                Image(systemName: "lock.fill").font(.caption).accessibilityLabel("Locked")
                VoiceWaveform(voice: voice)
                Button(action: voice.stop) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.canvas)
                        .frame(width: 34, height: 34)
                        .background(theme.text, in: Circle())
                        .frame(width: 48, height: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop recording")
            }
        }
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(theme.text.opacity(0.78))
        .padding(.leading, held ? 18 : 4)
    }

    @ViewBuilder
    private func review(_ theme: Theme) -> some View {
        @Bindable var voice = voice
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 2) {
                icon("trash", voice.edited ? "Delete recording and keep edits" : "Delete voice message") {
                    guard available() else { return }
                    if voice.edited { keep(voice.words) }
                    voice.discard()
                }
                icon(voice.playing ? "stop.fill" : "play.fill", voice.playing ? "Stop playback" : "Play recording",
                     action: voice.toggleReplay)
                VoiceWaveform(voice: voice)
                Text(time(voice.playing ? voice.position : voice.duration))
                    .monospacedDigit()
                    .font(.system(size: 14, weight: .medium))
                    .padding(.leading, 8)
            }
            .foregroundStyle(theme.text.opacity(0.78))
            .padding(.leading, 4)
            .padding(.trailing, 18)
            .padding(.top, 2)
            if voice.replayFailed { note("Couldn’t play this recording.") }
            if voice.phase == .transcribing {
                note("Transcribing…")
                    .padding(.bottom, 14)
            } else {
                if voice.needsText {
                    note(voice.transcription == nil ? "On-device transcription unavailable." : "No speech detected.")
                }
                HStack(alignment: .bottom, spacing: 8) {
                    TextField("Type a message", text: $voice.words, axis: .vertical)
                        .accessibilityLabel("Message text")
                        .lineLimit(1...5)
                        .font(.body)
                        .padding(.leading, 18)
                        .padding(.vertical, 12)
                    if voice.needsText, voice.message.isEmpty, let clip = voice.clip, canAttach {
                        action("Attach audio", theme) {
                            guard available() else { return }
                            Telemetry.shared.record(.voiceSend(mode: .audio))
                            attach(clip)
                            voice.discard()
                        }
                    } else {
                        action("Send text", theme) {
                            let suggest = !voice.fromShortcut && !seenAccess && !key.hasPrefix("chat:")
                            guard available(), !voice.message.isEmpty, send(voice.message, {
                                if suggest { offerAccess = true }
                            }) else { return }
                            Telemetry.shared.record(.voiceSend(mode: .transcribed))
                            voice.discard()
                        }
                        .disabled(voice.message.isEmpty)
                        .opacity(voice.message.isEmpty ? 0.35 : 1)
                    }
                }
            }
        }
    }

    private func action(_ label: String, _ theme: Theme, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(label)
                .font(.system(size: 14, weight: .semibold))
                .fixedSize()
                .padding(.horizontal, 13)
                .frame(height: 34)
                .foregroundStyle(theme.canvas)
                .background(theme.text, in: Capsule())
                .frame(height: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.trailing, 7)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 18)
    }

    private func icon(_ name: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 17, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func time(_ duration: TimeInterval) -> String {
        String(format: "%d:%02d", Int(duration) / 60, Int(duration) % 60)
    }
}

/// Glyphs have to be inside the glass. A sibling in GlassEffectContainer is
/// sampled by the material underneath even though it receives the touch.
struct VoiceMicrophone: View {
    let theme: Theme
    var held = false

    var body: some View {
        Image(systemName: "mic.fill")
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(held ? theme.canvas : theme.text.opacity(0.78))
            .frame(width: 38, height: 32)
            .background(theme.text.opacity(held ? 1 : 0.08), in: Capsule())
            .frame(width: 44, height: 48)
            .padding(.trailing, 4)
            .accessibilityHidden(true)
    }
}

private struct VoiceTouch: View {
    let voice: VoiceRecorder
    let canRecord: Bool
    @State private var start: Date?
    @GestureState private var pressing = false

    var body: some View {
        Color.clear
            .frame(width: 52, height: 48)
            .contentShape(Rectangle())
            #if DEBUG
            .onAppear {
                // Freeze the otherwise transient held state for a simulator capture.
                if ProcessInfo.processInfo.arguments.contains("-HermieVoiceHeldFixture") {
                    voice.fixture = true
                    voice.begin(held: true)
                }
            }
            #endif
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .updating($pressing) { _, pressing, _ in pressing = true }
                .onChanged { value in
                    guard canRecord else { return }
                    if start == nil {
                        start = value.time
                        voice.begin(held: true)
                    }
                    voice.move(.action(translation: value.translation))
                }
                .onEnded { value in
                    guard let start else { return }
                    self.start = nil
                    voice.move(.action(translation: value.translation, releasedAfter: value.time.timeIntervalSince(start)))
                })
            .onChange(of: pressing) {
                // A cancelled touch has no onEnded. Never leave the mic running.
                if !pressing, start != nil {
                    start = nil
                    if voice.phase == .held { voice.stop() }
                }
            }
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Record voice message")
            .accessibilityHint("Tap to record hands-free, or hold and release to review.")
            .accessibilityAction { if canRecord { voice.begin(held: false) } }
    }
}

private struct VoiceWaveform: View {
    let voice: VoiceRecorder
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let levels = voice.levels
        let live = voice.recording
        let progress = voice.position / max(voice.duration, 0.01)
        Canvas { context, size in
            let bars = max(1, Int(size.width / 4))
            let samples = live ? levels.suffix(bars) : levels[...]
            let stride = max(1, Double(samples.count) / Double(bars))
            for i in 0..<bars {
                let low = min(samples.endIndex, samples.startIndex + Int(Double(i) * stride))
                let high = min(samples.endIndex, samples.startIndex + Int(Double(i + 1) * stride))
                let peak = samples[low..<high].max() ?? 0
                let height = 3 + peak * (size.height - 3)
                let rect = CGRect(x: CGFloat(i * 4), y: (size.height - height) / 2, width: 2.5, height: height)
                let played = Double(i) < progress * Double(bars)
                context.fill(Path(roundedRect: rect, cornerRadius: 1.25), with: .color(.primary.opacity(played ? 1 : 0.48)))
            }
        }
        .opacity(live && reduceMotion ? 0 : 1)
        .frame(height: 26)
        .accessibilityHidden(true)
    }
}
