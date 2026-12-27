import Foundation
import WhisperKit

/// Wraps WhisperKit. Model files are downloaded once to
/// ~/Documents/huggingface/ and all inference runs on-device.
actor Transcriber {
    static let availableModels = [
        "openai_whisper-tiny.en",
        "openai_whisper-base.en",
        "openai_whisper-small.en"
    ]
    static let defaultModel = "openai_whisper-small.en"

    private var whisperKit: WhisperKit?
    private var loadedModel: String?

    /// Loads (downloading if needed) the given model. Safe to call repeatedly.
    func load(model: String) async throws {
        if loadedModel == model, whisperKit != nil { return }
        whisperKit = nil
        loadedModel = nil
        // Run on CPU+GPU, not the Neural Engine: on macOS 26 the ANE
        // recompiles the model (40 s+ each time), which made dictation
        // look frozen on "Transcribing…". The decoder stays on the CPU so a
        // busy browser tab or game can't slow live typing to a crawl.
        let compute = ModelComputeOptions(
            melCompute: .cpuAndGPU,
            audioEncoderCompute: .cpuAndGPU,
            textDecoderCompute: .cpuOnly,
            prefillCompute: .cpuOnly
        )
        // load: true — otherwise WhisperKit defers loading until the first
        // transcription, so "Ready" would show before the model is usable.
        let config = WhisperKitConfig(model: model,
                                      computeOptions: compute,
                                      verbose: false,
                                      load: true)
        let kit = try await WhisperKit(config)
        // Warm up with a second of silence so the first real dictation is fast.
        _ = try? await kit.transcribe(audioArray: [Float](repeating: 0, count: 16000))
        whisperKit = kit
        loadedModel = model
    }

    var currentModel: String? { loadedModel }

    /// A stretch of recognized speech and where it ends in the audio.
    struct Piece: Sendable {
        let words: [String]
        let endSample: Int
        /// Whisper's own test for "good enough, no retry needed".
        var sure = true
    }

    /// Lets a pass be dropped halfway when a better one is about to start.
    final class Stop: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return on }
        func set() { lock.lock(); on = true; lock.unlock() }
    }

    func transcribe(samples: [Float], names: [String] = [], stop: Stop? = nil) async throws -> String {
        try await pieces(samples: samples, live: false, names: names, stop: stop).flatMap(\.words).joined(separator: " ")
    }

    /// `live` passes run many times a second apart, so they skip Whisper's
    /// slow retries; the final pass keeps them for accuracy.
    /// `names` are spellings to listen out for. `onWords` gets the words read
    /// so far while the pass is still running.
    func pieces(samples: [Float], live: Bool, names: [String] = [],
                stop: Stop? = nil,
                onWords: (@Sendable ([String]) -> Void)? = nil) async throws -> [Piece] {
        guard let kit = whisperKit else {
            throw NSError(domain: "Whisperly", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Model not loaded yet"])
        }
        // Whisper invents words when a clip ends in silence.
        let samples = Self.trimTrailingSilence(samples)
        // Whisper needs at least ~0.5 s of audio to behave.
        guard samples.count > 8000 else { return [] }

        var options = DecodingOptions(
            task: .transcribe,
            language: "en",
            temperature: 0,
            temperatureFallbackCount: live ? 0 : 5
        )
        if !names.isEmpty, let tokenizer = kit.tokenizer {
            // Reads like the text just before this, so Whisper copies the spelling.
            options.promptTokens = tokenizer.encode(text: " I spoke with " + names.joined(separator: ", ") + ".")
                .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        }
        let results: [TranscriptionResult] = try await kit.transcribe(audioArray: samples,
                                                                      decodeOptions: options,
                                                                      callback: { progress in
            // The last word may still be half finished.
            onWords?(Self.cleanup(progress.text).split(separator: " ").dropLast().map(String.init))
            return stop?.isSet == true ? false : nil
        })
        return results.flatMap(\.segments).map { segment in
            Piece(words: Self.cleanup(segment.text).split(separator: " ").map(String.init),
                  endSample: Int(segment.end * 16000),
                  sure: segment.avgLogprob > -1 && segment.compressionRatio < 2.4)
        }
    }

    /// Drops near-digital silence from the end, keeping a short tail.
    static func trimTrailingSilence(_ samples: [Float]) -> [Float] {
        guard let last = samples.lastIndex(where: { abs($0) > 0.004 }) else { return [] }
        return Array(samples.prefix(last + 4800))
    }

    /// Strips Whisper special tokens and tidies whitespace.
    static func cleanup(_ text: String) -> String {
        var out = text.replacingOccurrences(of: "<\\|[^|]*\\|>",
                                            with: "",
                                            options: .regularExpression)
        // Whisper emits bracketed noise labels on silence, e.g. [BLANK_AUDIO].
        out = out.replacingOccurrences(of: "\\[[^\\]]*\\]|\\(silence\\)",
                                       with: "",
                                       options: [.regularExpression, .caseInsensitive])
        out = out.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return out
    }
}
