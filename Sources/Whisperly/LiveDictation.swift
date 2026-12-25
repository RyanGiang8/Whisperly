import Foundation

/// Turns a stream of repeated transcriptions into words that are safe to
/// type. Whisper revises its last few words as it hears more, so a word only
/// counts as confirmed once two passes in a row agree on it, and the newest
/// word of a pass is never confirmed.
struct LiveTranscript {
    /// Words from audio that has been finalized and is no longer re-read.
    private(set) var frozen: [String] = []
    /// Words confirmed so far (what should be typed at the cursor).
    private(set) var confirmed: [String] = []
    /// Everything heard in the latest pass, confirmed or not.
    private(set) var latest: [String] = []

    /// Feed one pass over the current audio window.
    mutating func ingest(_ window: [String]) {
        let heard = frozen + window
        var agreed = 0
        // Compare the words, not their commas and capitals: those flip from
        // pass to pass and would hold everything back.
        while agreed < min(heard.count, latest.count),
              Self.key(heard[agreed]) == Self.key(latest[agreed]) { agreed += 1 }
        latest = heard

        let stable = Array(heard.prefix(min(agreed, max(0, heard.count - 1))))
        guard stable.count > confirmed.count else { return }

        // Keep what's already typed unless a word really changed: comma and
        // capital fixes wait for the final pass, so text doesn't flicker.
        let firstChange = confirmed.indices.first { Self.key(confirmed[$0]) != Self.key(stable[$0]) }
        let keep = firstChange ?? confirmed.count
        confirmed = Array(confirmed.prefix(keep)) + stable.dropFirst(keep)
    }

    /// What to show while a pass is still reading: everything known so far,
    /// plus any words it has found past that.
    func preview(reading window: [String]) -> [String] {
        latest + (frozen + window).dropFirst(latest.count)
    }

    /// Lock in the first `count` words of the window so their audio can be
    /// dropped. Returns false if they aren't all confirmed yet.
    mutating func freeze(_ words: [String]) -> Bool {
        let total = frozen.count + words.count
        guard confirmed.count >= total else { return false }
        // The newest pass heard the most context, so take its punctuation now,
        // while the text to fix is still short.
        frozen += words
        confirmed.replaceSubrange(0..<total, with: frozen)
        latest.replaceSubrange(0..<total, with: frozen)
        return true
    }

    /// Lock in everything so far. For when you finished a sentence, paused,
    /// and have started on the next one.
    mutating func freezeAll() {
        frozen = latest
        confirmed = latest
    }

    /// A quicker, rougher reading, with the words already read properly put in
    /// place of its guesses.
    func improving(_ rough: [String]) -> [String] {
        let count = min(latest.count, rough.count)
        guard count > 0 else { return rough }
        let same = zip(latest, rough).filter { Self.key($0) == Self.key($1) }.count
        guard same * 10 >= count * 7 else { return rough }
        return Array(latest.prefix(count) + rough.dropFirst(count))
    }

    // MARK: - Working in recognized pieces

    mutating func ingest(pieces: [[String]], tidy: Bool) {
        ingest(Self.words(pieces, tidy: tidy))
    }

    /// Lock in pieces up to the last finished sentence, so the audio is never
    /// cut mid-sentence. `force` cuts at any piece when a sentence runs very
    /// long. `trusting` takes one good pass as enough, for when nothing is
    /// being typed yet. Returns how many pieces were locked, or nil if it
    /// isn't safe yet.
    mutating func freezeFinished(pieces: [[String]], tidy: Bool, force: Bool, trusting: Bool = false) -> Int? {
        let finished = pieces.dropLast().lastIndex { $0.last.map(TextTidier.endsSentence) ?? false }
        guard let last = finished ?? (force && pieces.count > 1 ? pieces.count - 2 : nil) else { return nil }
        let done = Self.words(Array(pieces[...last]), tidy: tidy)
        let all = Self.words(pieces, tidy: tidy)
        if trusting { confirmed = latest }
        guard !done.isEmpty, done.map(Self.key) == all.prefix(done.count).map(Self.key),
              freeze(done) else { return nil }
        return last + 1
    }

    /// The whole text once the final pass over the remaining audio is in.
    func finished(with ending: String) -> String {
        let start = frozen.joined(separator: " ")
        guard !start.isEmpty, !ending.isEmpty else { return start + ending }
        let midSentence = !TextTidier.endsSentence(start)
        return start + " " + (midSentence ? TextTidier.continuing(ending) : ending)
    }

    private static func words(_ pieces: [[String]], tidy: Bool) -> [String] {
        let words = pieces.flatMap { $0 }
        guard tidy else { return words }
        return TextTidier.clean(words.joined(separator: " ")).split(separator: " ").map(String.init)
    }

    private static func key(_ word: String) -> String {
        word.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}
