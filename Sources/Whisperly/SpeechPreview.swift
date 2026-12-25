import AVFoundation
import Speech

/// The words you see while you're still talking. Uses the speech engine built
/// into macOS, which keeps up word by word; it runs on this Mac only and
/// nothing is sent anywhere. The text that gets typed still comes from Whisper.
/// If you don't allow it, the preview falls back to Whisper's own passes.
@MainActor
final class SpeechPreview {
    /// Everything heard so far in this dictation.
    var onWords: (([String]) -> Void)?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var run = 0
    private var settled: [String] = []      // earlier phrases, before a pause
    private var phrase: [String] = []

    private nonisolated static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000,
                                                          channels: 1, interleaved: false)!

    static func requestPermission() {
        guard SFSpeechRecognizer.authorizationStatus() == .notDetermined else { return }
        SFSpeechRecognizer.requestAuthorization { _ in }
    }

    /// Returns where to send audio, or nil if the preview isn't available.
    func start(names: [String]) -> (@Sendable ([Float]) -> Void)? {
        stop()
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer, recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else { return nil }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        request.contextualStrings = Array(names.prefix(100))
        self.request = request
        settled = []
        phrase = []
        run += 1
        let current = run
        task = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            guard let words = result?.bestTranscription.formattedString
                .split(whereSeparator: \.isWhitespace).map(String.init) else { return }
            DispatchQueue.main.async { self?.heard(words, in: current) }
        }
        let format = Self.format
        return { samples in
            guard !samples.isEmpty,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            request.append(buffer)
        }
    }

    func stop() {
        run += 1
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }

    private func heard(_ words: [String], in current: Int) {
        guard current == run, !words.isEmpty else { return }
        // After a pause the engine starts a new phrase and forgets the last
        // one, so keep that one here.
        if Self.isNewPhrase(words, after: phrase) { settled += phrase }
        phrase = words
        onWords?(settled + phrase)
    }

    nonisolated static func isNewPhrase(_ words: [String], after old: [String]) -> Bool {
        guard old.count >= 2, words.count < old.count else { return false }
        func key(_ word: String) -> String { word.lowercased().filter { $0.isLetter || $0.isNumber } }
        let same = zip(words, old).filter { key($0) == key($1) }.count
        return words.count <= old.count / 2 + 1 && same * 2 < words.count + 1
    }
}
