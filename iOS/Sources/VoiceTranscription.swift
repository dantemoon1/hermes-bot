import AVFAudio
import Speech

/// Use only models already installed on this device. The newer offline model covers
/// long recordings. Dictation supports additional devices and languages.
enum VoiceTranscription {
    static func text(for clip: VoiceClip, locale: Locale = .current) async throws -> String? {
        if SpeechTranscriber.isAvailable,
           let language = await SpeechTranscriber.supportedLocale(equivalentTo: locale),
           await SpeechTranscriber.installedLocales.contains(language) {
            let speech = SpeechTranscriber(locale: language, preset: .transcription)
            if let text = try? await read(clip, with: speech, results: speech.results, text: { $0.text }) {
                return text
            }
        }
        try Task.checkCancellation()
        if let language = await DictationTranscriber.supportedLocale(equivalentTo: locale),
           await DictationTranscriber.installedLocales.contains(language) {
            let dictation = DictationTranscriber(locale: language, preset: .longDictation)
            return try await read(clip, with: dictation, results: dictation.results) { $0.text }
        }
        return nil
    }

    private static func read<Results: AsyncSequence & Sendable>(
        _ clip: VoiceClip, with module: any SpeechModule, results: Results,
        text: @escaping @Sendable (Results.Element) -> AttributedString
    ) async throws -> String where Results.Element: SpeechModuleResult {
        try Task.checkCancellation()
        let analyzer = SpeechAnalyzer(modules: [module])
        return try await withTaskCancellationHandler {
            try await analyzer.start(inputAudioFile: AVAudioFile(forReading: clip.url), finishAfterFile: true)
            var words = ""
            for try await part in results where part.isFinal {
                words += String(text(part).characters)
            }
            return words.trimmingCharacters(in: .whitespacesAndNewlines)
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}
