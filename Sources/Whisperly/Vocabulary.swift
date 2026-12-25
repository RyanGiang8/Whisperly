import AppKit

/// Names and words Whisper tends to get wrong. Each word can carry the ways it
/// has been misheard. Nothing here leaves the Mac.
@MainActor
final class Vocabulary: ObservableObject {
    struct Entry: Codable, Identifiable, Equatable {
        var word: String
        var heard: [String] = []
        var id: String { word }
    }

    static let shared = Vocabulary()

    @Published private(set) var entries: [Entry] = [] {
        didSet { sounds = entries.map { Sound(word: $0.word, heard: Set($0.heard), fold: Self.fold($0.word)) } }
    }

    var words: [String] { entries.map(\.word) }

    /// The list, ready to compare against speech.
    private struct Sound {
        let word: String, heard: Set<String>, fold: String, skeleton: String
        init(word: String, heard: Set<String>, fold: String) {
            self.word = word; self.heard = heard; self.fold = fold
            skeleton = Vocabulary.skeleton(fold)
        }
    }
    private var sounds: [Sound] = []

    /// Menu/window toggle. Picks up a name when you fix it after dictating.
    @Published var learns: Bool {
        didSet { store.set(learns, forKey: "learnCorrections") }
    }

    private let store: UserDefaults

    init(store: UserDefaults = .standard) {
        self.store = store
        learns = store.object(forKey: "learnCorrections") as? Bool ?? true
        if let data = store.data(forKey: "vocabulary"),
           let saved = try? JSONDecoder().decode([Entry].self, from: data) { load(saved) }
    }

    private func load(_ saved: [Entry]) { entries = saved }

    /// Remember a correction. If what was heard is an everyday word, only the
    /// name is kept, so "gang" doesn't turn into "Giang" from now on.
    func learn(heard: String, word: String) {
        let ordinary = heard.split(separator: " ").allSatisfy { Self.isEveryday($0.lowercased()) }
        add(word, heardAs: ordinary ? nil : heard)
    }

    func add(_ text: String, heardAs heard: String? = nil) {
        let word = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !Self.fold(word).isEmpty, word.count <= 60 else { return }
        // "chillo" then "Chillō": the newer spelling wins.
        let i = entries.firstIndex { Self.fold($0.word) == Self.fold(word) }
        var entry = i.map { entries[$0] } ?? Entry(word: word)
        entry.word = word
        if let heard {
            let sound = Self.words(heard).joined(separator: " ")
            if !sound.isEmpty, sound != Self.words(word).joined(separator: " "), !entry.heard.contains(sound) {
                // A sound can only mean one word: the latest correction wins.
                for j in entries.indices { entries[j].heard.removeAll { $0 == sound } }
                entry.heard.append(sound)
            }
        }
        if let i { entries[i] = entry } else { entries.insert(entry, at: 0) }
        save()
    }

    func remove(_ entry: Entry) {
        entries.removeAll { $0.id == entry.id }
        save()
    }

    private func save() {
        store.set(try? JSONEncoder().encode(entries), forKey: "vocabulary")
    }

    // MARK: - Fixing what was heard

    /// Swaps misheard words for the ones on the list, keeping punctuation.
    func fix(_ words: [String]) -> [String] {
        guard !entries.isEmpty else { return words }
        var out: [String] = []
        var i = 0
        while i < words.count {
            var matched = false
            // Longest first: "whisper lee" before "whisper".
            for length in stride(from: min(4, words.count - i), through: 1, by: -1) {
                let run = Array(words[i..<i + length])
                // Don't join words across a comma or full stop.
                guard run.dropLast().allSatisfy({ $0.last!.isLetter || $0.last!.isNumber }),
                      let word = match(run) else { continue }
                let first = run[0], last = run[length - 1]
                let lead = first.prefix { !$0.isLetter && !$0.isNumber }
                var tail = String(last.reversed().prefix { !$0.isLetter && !$0.isNumber }.reversed())
                if let s = Self.possessive(last), Self.possessive(word) == nil { tail = s + tail }
                out += (lead + word + tail).split(separator: " ").map(String.init)
                i += length
                matched = true
                break
            }
            if !matched { out.append(words[i]); i += 1 }
        }
        return out
    }

    func fix(_ text: String) -> String {
        fix(text.split(separator: " ").map(String.init)).joined(separator: " ")
    }

    private func match(_ run: [String]) -> String? {
        var bare = run.map { $0.trimmingCharacters(in: CharacterSet.alphanumerics.inverted) }
        if let s = Self.possessive(run[run.count - 1]) { bare[bare.count - 1].removeLast(s.count) }
        let spoken = bare.joined(separator: " ")
        let heard = Self.words(spoken).joined(separator: " ")
        guard !heard.isEmpty else { return nil }
        if let known = sounds.first(where: { $0.heard.contains(heard) }) { return known.word }

        let sound = Self.fold(spoken)
        for entry in sounds {
            if sound == entry.fold {
                // "mark this down" is not Mark. An everyday word keeps the
                // capital Whisper gave it.
                if run.count == 1, Self.isEveryday(spoken.lowercased()), spoken.first?.isLowercase == true,
                   entry.word.first?.isUppercase == true { return nil }
                return entry.word
            }
        }
        // Close in sound. Never replaces a single real word on a guess, and
        // two real words only when they run together almost exactly.
        guard sound.count >= 5 else { return nil }
        let everyday = run.count == 1 && Self.isEveryday(spoken)
        guard !everyday else { return nil }
        let bones = Self.skeleton(sound)
        return sounds.first { entry in
            let target = entry.fold
            guard target.count >= 5, bones == entry.skeleton else { return false }
            let allowed = run.count > 1 ? (target.count >= 8 ? 2 : 1) : max(1, target.count / 3)
            return Self.distance(sound, target) <= allowed
        }?.word
    }

    /// Names on the list that something in `words` sounds a bit like. Whisper
    /// hears these far better when told about them first, but every extra name
    /// slows it down, so it only gets the likely ones.
    func hints(for words: [String]) -> [String] {
        guard !sounds.isEmpty else { return [] }
        var found: [String] = []
        for i in words.indices {
            for length in 1...3 where i + length <= words.count {
                let run = words[i..<i + length].map { $0.trimmingCharacters(in: CharacterSet.alphanumerics.inverted) }
                let spoken = run.joined(separator: " ")
                let sound = Self.fold(spoken)
                guard sound.count >= 3 else { continue }
                let opensSentence = i == 0 || TextTidier.endsSentence(words[i - 1])
                let looksNamed = run.allSatisfy { $0.first?.isUppercase == true } && !(opensSentence && length == 1)
                let bones = Self.skeleton(sound)
                for entry in sounds where !found.contains(entry.word) {
                    let off = Self.distance(bones, entry.skeleton)
                    let far = Double(Self.distance(sound, entry.fold)) / Double(max(sound.count, entry.fold.count))
                    // Everyday words only count if Whisper took them for a
                    // name ("Kilo Cafe").
                    let ordinary = length == 1 && !looksNamed && Self.isEveryday(spoken.lowercased())
                    if entry.heard.contains(sound)
                        || (!ordinary && (off == 0 && far <= 0.6 || off == 1 && far <= 0.5 && (looksNamed || length == 1))) {
                        found.append(entry.word)
                    }
                }
            }
        }
        return Array(found.prefix(6))
    }

    // MARK: - Learning from corrections

    /// Compares what was typed with what you changed it to. Returns the words
    /// worth remembering: a name or unusual word that sounds like the original.
    static func corrections(from typed: String, to edited: String) -> [(heard: String, word: String)] {
        let a = typed.split(whereSeparator: \.isWhitespace).map(String.init)
        let b = edited.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !a.isEmpty, !b.isEmpty, a.count < 600, b.count < 600, a != b else { return [] }

        // Longest common subsequence, then look at the gaps between matches.
        var table = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in a.indices.reversed() {
            for j in b.indices.reversed() {
                table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        // Mostly rewritten: not a correction.
        guard Double(table[0][0]) >= Double(a.count) * 0.6 else { return [] }

        var found: [(String, String)] = []
        var i = 0, j = 0
        while i < a.count || j < b.count {
            let i0 = i, j0 = j
            while i < a.count || j < b.count {
                if i < a.count, j < b.count, a[i] == b[j] { break }
                if j >= b.count || (i < a.count && table[i + 1][j] >= table[i][j + 1]) { i += 1 } else { j += 1 }
            }
            if i > i0, j > j0, i - i0 <= 3, j - j0 <= 2,
               let pair = lesson(Array(a[i0..<i]), Array(b[j0..<j]), startsSentence: j0 == 0 || TextTidier.endsSentence(b[j0 - 1])) {
                found.append(pair)
            }
            while i < a.count, j < b.count, a[i] == b[j] { i += 1; j += 1 }
        }
        return found
    }

    private static func lesson(_ old: [String], _ new: [String], startsSentence: Bool) -> (String, String)? {
        // Two single words changed side by side: judge them one at a time.
        func bare(_ words: [String]) -> String {
            var words = words
            if let s = possessive(words[words.count - 1]) {
                let last = words[words.count - 1].trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
                words[words.count - 1] = String(last.dropLast(s.count))
            }
            return words.joined(separator: " ").trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        }
        let heard = bare(old), word = bare(new)
        guard word.count >= 3, word.filter(\.isLetter).count * 2 > word.count, heard != word,
              !word.contains(where: { ".,?!;:/@".contains($0) }) else { return nil }
        // Only capitals changed: worth keeping for names ("chillo" → "Chillo"),
        // not for the start of a sentence.
        let same = heard.lowercased() == word.lowercased()
        if same, startsSentence || isEveryday(word.lowercased()) { return nil }
        // Ordinary words are edits, not names.
        let named = word.first!.isUppercase && !startsSentence
        guard new.contains(where: { !isEveryday($0.trimmingCharacters(in: .punctuationCharacters).lowercased()) })
                || (named && new.count == 1 && !same) else { return nil }
        // Some names look nothing like they sound ("Sersha", "Saoirse"), so be
        // more forgiving when neither spelling is a real word.
        let x = skeleton(fold(heard)), y = skeleton(fold(word))
        let bothOdd = !isEveryday(heard.lowercased()) && !isEveryday(word.lowercased())
            && (x.first == y.first && y.count >= 2 && distance(x, y) <= 1 || sharesLetters(fold(heard), fold(word)))
        guard same || bothOdd || soundsAlike(heard, word) else { return nil }
        return (heard, word)
    }

    /// "Voichek" and "Wojciech" are mostly the same letters; "Priya" and
    /// "Saoirse" aren't, so swapping one person for another teaches nothing.
    private static func sharesLetters(_ a: String, _ b: String) -> Bool {
        var left = Array(b), shared = 0
        for letter in a { if let i = left.firstIndex(of: letter) { left.remove(at: i); shared += 1 } }
        return shared >= 4 && Double(shared) >= Double(max(a.count, b.count)) * 0.6
    }

    static func soundsAlike(_ a: String, _ b: String) -> Bool {
        let x = fold(a), y = fold(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        let close = Double(distance(x, y)) / Double(max(x.count, y.count))
        let bones = distance(skeleton(x), skeleton(y))
        return close <= 0.34 || (close <= 0.6 && bones == 0) || (close <= 0.5 && bones <= 1 && skeleton(y).count >= 3)
    }

    // MARK: - Sound and spelling

    /// "Chillō’s" and "chillos" look the same here.
    nonisolated static func fold(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en"))
            .lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map { fold(String($0)) }.filter { !$0.isEmpty }
    }

    /// The consonants you hear: "Geoffrey" and "Jeffrey" come out alike.
    nonisolated static func skeleton(_ folded: String) -> String {
        var s = folded
        for (from, to) in [("tch", "J"), ("sch", "S"), ("ch", "J"), ("sh", "S"), ("ph", "f"), ("gh", ""), ("ck", "k"), ("kn", "n"),
                           ("wr", "r"), ("wh", "w"), ("ce", "se"), ("ci", "si"), ("cy", "sy"), ("ge", "Je"), ("gi", "Ji"),
                           ("dg", "J"), ("qu", "kw"), ("x", "ks"), ("c", "k"), ("q", "k"), ("z", "s"), ("j", "J")] {
            s = s.replacingOccurrences(of: from, with: to)
        }
        var out = ""
        for (i, c) in s.enumerated() {
            if "aeiouyhw".contains(c) { if i == 0 { out.append("a") }; continue }
            if out.last != c { out.append(c) }
        }
        return out
    }

    nonisolated static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        var row = Array(0...b.count)
        for i in 0..<a.count {
            var previous = row[0]
            row[0] = i + 1
            for j in 0..<b.count {
                let old = row[j + 1]
                row[j + 1] = a[i] == b[j] ? previous : min(previous, old, row[j]) + 1
                previous = old
            }
        }
        return row[b.count]
    }

    private nonisolated static func possessive(_ word: String) -> String? {
        let bare = word.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        return ["'s", "’s"].first { bare.lowercased().hasSuffix($0) }
    }

    private static var known: [String: Bool] = [:]

    /// In the Mac's English dictionary?
    static func isEveryday(_ word: String) -> Bool {
        if let answer = known[word] { return answer }
        let range = NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0, language: "en", wrap: false,
                                                        inSpellDocumentWithTag: 0, wordCount: nil)
        known[word] = range.length == 0
        return range.length == 0
    }
}
