import Foundation
import NaturalLanguage

/// Turns a raw transcript into something you'd have written: `clean` drops
/// filler words and stutters, `layout` adds paragraphs, lists and email
/// spacing. Plain rules, no AI, so it's instant and never invents words.
enum TextTidier {
    static func tidy(_ text: String) -> String { layout(clean(text)) }

    // MARK: - Filler words

    private static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "uhm", "erm", "er", "hmm", "mm", "ah"]
    /// Words people double by accident ("I I think"). Leaves out ones that
    /// can be doubled on purpose, like "had had" or "very very".
    private static let stutters: Set<String> = ["i", "the", "a", "an", "and", "to", "we", "it", "is", "of", "in",
                                                "my", "so", "but", "you", "for", "on", "if", "they", "he", "she"]

    static func clean(_ text: String) -> String {
        var out: [String] = []
        var capitalizeNext = false
        for token in unquoted(text).split(separator: " ").map(String.init) {
            let word = key(token)
            if fillers.contains(word), token.filter(\.isLetter) != "ER" {
                let startsSentence = out.last.map(endsSentence) ?? true
                if startsSentence {
                    capitalizeNext = true
                } else if let mark = token.last, ".?!".contains(mark) {
                    out[out.count - 1] = trimmingComma(out[out.count - 1]) + String(mark)
                } else if token.hasSuffix(","), !isGreeting(out), !isListing(out) {
                    out[out.count - 1] = trimmingComma(out[out.count - 1])
                }
                continue
            }
            if stutters.contains(word), let last = out.last, key(last) == word, !endsSentence(last) {
                out[out.count - 1] = last.first!.isUppercase ? capitalized(token) : token
                continue
            }
            out.append(capitalizeNext ? capitalized(token) : token)
            capitalizeNext = false
        }
        var result = out.joined(separator: " ")
        // Only when set off by commas: "it was, like, huge", not "I like it".
        result = replace(result, #"(?i),\s+(?:you know|i mean|like),\s+"#) { _ in " " }
        result = replace(result, #"(?<=^|[.?!]\s)You know, (\w)"#) { $0[1].uppercased() }
        return punctuated(result)
    }

    /// Whisper sometimes decides the opening line is a quotation. Quotes later
    /// on, as in: he said "hello", are left alone.
    private static func unquoted(_ text: String) -> String {
        let quotes: Set<Character> = ["\"", "“", "”"]
        guard let mark = text.first, quotes.contains(mark) else { return text }
        var out = String(text.dropFirst())
        if let close = out.firstIndex(where: quotes.contains) { out.remove(at: close) }
        return out
    }

    /// One space after punctuation, none before it, and a capital to open
    /// each sentence. Leaves things like "3.5", "5:30" and "ryan.com" alone.
    private static func punctuated(_ text: String) -> String {
        var out = replace(text, #"\s+([,.?!;:])(?=\s|$)"#) { $0[1] }
        out = replace(out, #"([a-z]{2}[.?!])([A-Z][a-z]|I\b)"#) { $0[1] + " " + $0[2] }
        out = replace(out, #"([A-Za-z],)([A-Za-z])"#) { $0[1] + " " + $0[2] }
        out = replace(out, #"[,;]+([.?!])"#) { $0[1] }
        out = replace(out, #"(?<![\w'’])i(?=(?:['’](?:m|ve|ll|d))?(?:[\s,?!]|$))"#) { _ in "I" }
        out = replace(out, #"([a-z]{3}[.?!]\s+)([a-z])(?![\w]*\.\w)"#) { $0[1] + $0[2].uppercased() }
        return capitalized(out)
    }

    /// For text that carries on a sentence: "The tables" → "the tables".
    /// Only touches everyday words, so names keep their capital.
    static func continuing(_ text: String) -> String {
        let small: Set<String> = ["the", "a", "an", "and", "but", "or", "so", "because", "that", "this", "these", "those",
                                  "to", "of", "in", "on", "at", "for", "with", "from", "by", "as", "if", "when", "while",
                                  "which", "who", "it", "it's", "we", "they", "you", "he", "she", "is", "are", "was",
                                  "were", "then", "than", "my", "our", "your", "their", "said", "also"]
        let word = text.prefix { !$0.isWhitespace }
        return small.contains(key(String(word))) ? word.lowercased() + text.dropFirst(word.count) : text
    }

    // MARK: - Layout

    private static let title = #"(?:Dr|Mr|Mrs|Ms|Mx|Prof|Professor)\.?\s+"#
    private static let name = #"(?:[A-Z][\w'’-]*|everyone|everybody|all|team|there|folks|friends|and|both|hiring manager|sir or madam|sir|madam)"#
    private static let hi = #"(?:Hi|Hey|Hello|Dear|Good morning|Good afternoon|Good evening)"#
    private static let greetings = [
        #"^To whom it may concern[,.:]?\s+"#,
        "^" + hi + ",?(?:\\s+(?:" + title + ")?" + name + #"){1,5}[,.!]\s+"#,
        // Whisper sometimes leaves the comma out: "Hi Sarah I hope…"
        "^" + hi + ",?\\s+(?:" + title + ")?" + #"[A-Z][\w'’-]*\s+(?=(?:I|I'm|I've|I'd|We|We're|We've|Thanks|Thank|Just|Hope|This|It|It's|My|Following|As|Please|Could|Can)\b)"#,
    ]
    private static let farewell = #"(?i:thanks|thank you|many thanks|all the best|best wishes|(?:best |kind |warm |kindest |warmest )?regards|yours (?:truly|sincerely|faithfully)|best|cheers|sincerely|respectfully|talk soon|speak soon|see you soon|take care)(?i: again| so much| very much| in advance)?"#

    static func layout(_ text: String) -> String {
        var body = applySpokenCommands(text)

        // Greeting and sign-off get their own lines, but only in something
        // email-sized, not a quick "Hey Sam, running late."
        var subject = "", greeting = "", signOff = ""
        if let line = first(body, #"^Subject(?: line)?(?: is)?[:,.]?\s+[^.?!\n]+[.?!]\s+(?=(?:Hi|Hey|Hello|Dear|Good|To whom)\b)"#) {
            subject = "Subject: " + capitalized(trimmed(replace(line, #"^Subject(?: line)?(?: is)?[:,.]?\s+"#) { _ in "" }))
            if subject.hasSuffix(".") { subject.removeLast() }
            body = String(body.dropFirst(line.count))
        }
        let hello = greetings.lazy.compactMap { first(body, $0) }.first
        let bye = first(body, #"(?:(?<=[.?!,]\s)|(?<=\n))"# + farewell + #"(?:[,.]?(?:\s+(?:[A-Z][\w'’-]*|and)){1,4})?[.!,]?$"#)
        let count = sentences(body).count
        if let hello, bye != nil || count >= 4 {
            greeting = replace(trimmed(hello), #"^(Hi|Hey|Hello|Dear),"#) { $0[1] }
            greeting = greeting.trimmingCharacters(in: CharacterSet(charactersIn: ".,")) + (greeting.hasSuffix("!") ? "" : ",")
            body = capitalized(trimmed(String(body.dropFirst(hello.count))))
        }
        if let bye, !greeting.isEmpty || count >= 5 {
            body = trimmed(String(body.dropLast(bye.count)))
            if body.hasSuffix(",") { body = body.dropLast() + "." }
            signOff = formatSignOff(bye)
        }

        if !greeting.isEmpty { body = splitRunOns(body) }
        let blocks = body.components(separatedBy: "\n\n").map(trimmed).filter { !$0.isEmpty }
        let isLong = !greeting.isEmpty || count >= 5
        let laidOut = blocks.map { $0.contains("\n") ? $0 : paragraphs($0, split: isLong) }
        return ([subject, greeting] + laidOut + [signOff]).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// "new paragraph", "new line", "bullet point", "scratch that".
    private static func applySpokenCommands(_ text: String) -> String {
        var out = text
        while let range = out.range(of: #"(?i)[\s,.]*\bscratch that\b[,.!]?"#, options: .regularExpression) {
            let kept = sentences(trimmed(String(out[..<range.lowerBound]))).dropLast().joined(separator: " ")
            let rest = trimmed(String(out[range.upperBound...]))
            out = [kept, capitalized(rest)].filter { !$0.isEmpty }.joined(separator: " ")
        }

        // Skip mentions such as "start a new paragraph" or "that bullet point".
        let notMention = #"(?<!\b(?:a|an|the|this|that|each|every|another|my|our|your|one)\s)"#
        func command(_ phrase: String, _ replacement: String) {
            out = replace(out, #"(?i)(^|[.?!,:]?\s+)"# + notMention + "(?:" + phrase + #")\b[,.:]?\s*(\S?)"#) { groups in
                let mark = trimmed(groups[1])
                return (mark == "," ? "" : mark) + replacement + groups[2].uppercased()
            }
        }
        command("new paragraph|next paragraph", "\n\n")
        command("new line|next line", "\n")
        command("(?:next |new )?bullet point|next bullet|new bullet", "\n• ")

        guard out.contains("\n• ") else { return trimmed(out) }
        var lines = trimmed(out).components(separatedBy: "\n")
        for i in lines.indices {
            if lines[i].hasPrefix("• ") {
                lines[i] = "• " + listItem(String(lines[i].dropFirst(2)))
            } else if i + 1 < lines.count, lines[i + 1].hasPrefix("• "), !lines[i].isEmpty {
                lines[i] = withColon(lines[i])
            }
        }
        return lines.joined(separator: "\n")
    }

    private static let cue = #"^(?:Also|Anyway|Anyways|Another thing|On another note|On a different note|In other news|Separately|As for|Moving on|By the way|Finally|Lastly|Overall|In conclusion|To wrap up|(?:Please )?[Ll]et me know|Looking forward)\b"#

    private static func paragraphs(_ text: String, split: Bool) -> String {
        let all = sentences(text)
        var blocks: [String] = []
        var current: [String] = []
        func flush() {
            if !current.isEmpty { blocks.append(current.joined(separator: " ")) }
            current = []
        }

        let steps = numberedSteps(all)
        var i = 0
        while i < all.count {
            if let steps, i == steps.range.lowerBound {
                let intro = current.popLast()
                flush()
                let list = steps.items.enumerated().map { "\($0 + 1). \($1)" }.joined(separator: "\n")
                blocks.append(intro.map { withColon($0) + "\n" + list } ?? list)
                i = steps.range.upperBound
                continue
            }
            if let list = inlineList(all[i]) ?? spokenList(all[i]) {
                if let before = list.before { current.append(before) }
                flush()
                blocks.append(list.text)
                i += 1
                continue
            }
            if split {
                let words = current.joined(separator: " ").split(separator: " ").count
                let newTopic = current.count >= 2 && first(all[i], cue) != nil
                // "That gives us time…" belongs with the sentence before it.
                let leansBack = first(all[i], #"^(?:That|This|These|Those|It|He|She|They|So|And|But|Then|Because|Which)\b"#) != nil
                if newTopic || (current.count >= 4 && words >= 45 && !leansBack) { flush() }
            }
            current.append(all[i])
            i += 1
        }
        flush()
        return blocks.joined(separator: "\n\n")
    }

    /// "First, … Second, … Third, …" becomes a numbered list. Needs three
    /// steps in order, so an ordinary "First, …" sentence stays prose.
    private static func numberedSteps(_ all: [String]) -> (range: Range<Int>, items: [String])? {
        let openers = [#"^(?:First|Firstly|First of all|Number one|Number 1|Step one|Step 1)[,.:]?\s+"#,
                       #"^(?:Second|Secondly|Number two|Number 2|Step two|Step 2)[,.:]?\s+"#,
                       #"^(?:Third|Thirdly|Number three|Number 3|Step three|Step 3)[,.:]?\s+"#,
                       #"^(?:Fourth|Fourthly|Number four|Number 4|Step four|Step 4)[,.:]?\s+"#,
                       #"^(?:Fifth|Fifthly|Number five|Number 5|Step five|Step 5)[,.:]?\s+"#]
        let last = #"^(?:Finally|Lastly|And finally|And lastly)[,.:]?\s+"#
        var starts: [(index: Int, opener: String)] = []
        for (i, sentence) in all.enumerated() {
            if starts.count < openers.count, let hit = first(sentence, openers[starts.count]) {
                starts.append((i, hit))
            } else if starts.count >= 2, let hit = first(sentence, last) {
                starts.append((i, hit))
                break
            }
        }
        guard starts.count >= 3 else { return nil }
        let end = starts.last!.index + 1
        let items = starts.enumerated().map { n, start -> String in
            let stop = n + 1 < starts.count ? starts[n + 1].index : end
            let text = all[start.index..<stop].joined(separator: " ")
            return capitalized(String(text.dropFirst(start.opener.count)))
        }
        return (starts[0].index..<end, items)
    }

    /// "Shopping list: milk, eggs, and bread." becomes bullets.
    private static func inlineList(_ sentence: String) -> (before: String?, text: String)? {
        var intro = "", rest = ""
        if let colon = sentence.range(of: ": ") {
            intro = String(sentence[..<colon.lowerBound])
            rest = String(sentence[colon.upperBound...])
        } else if let lead = first(sentence, #"(?i)^(?:my |the |our |here's (?:my|the|our) )?(?:\w+ )?(?:list|agenda)(?: is)?,\s+"#) {
            intro = replace(trimmed(lead), #"(?i)(?: is)?,$"#) { _ in "" }
            rest = String(sentence.dropFirst(lead.count))
        } else {
            return nil
        }
        let items = rest.components(separatedBy: ", ")
            .flatMap { part -> [String] in
                let part = replace(part, #"^(?:and|or)\s+"#) { _ in "" }
                return part.components(separatedBy: " and ")
            }
            .map(trimmed).filter { !$0.isEmpty }
        guard rest.contains(", "), items.count >= 3,
              items.allSatisfy({ $0.split(separator: " ").count <= 6 }) else { return nil }
        return (nil, bullets(intro, items))
    }

    private static func bullets(_ intro: String, _ items: [String]) -> String {
        intro + ":\n" + items.map { "• " + listItem($0) }.joined(separator: "\n")
    }

    /// "…and a few key talking points would be metrics, retention, as well as
    /// budget." becomes bullets under "A few key talking points would be:".
    /// Needs a word that announces a list, so "the walls are red, white, and
    /// blue" stays a sentence.
    private static func spokenList(_ sentence: String) -> (before: String?, text: String)? {
        let announces = #"(?:points|topics|items|things|priorities|goals|updates|tasks|steps|questions|highlights|reminders|options|reasons|deliverables|ingredients|supplies|areas|changes|issues|requests)"#
        guard !sentence.hasSuffix("?"),
              let lead = first(sentence, "(?i)^[^,]*?\\b" + announces + #"\b[^,]{0,60}?\b(?:is|are|were|would be|will be|include|includes|including)[,:]?\s+(?=[^,]+,)"#)
        else { return nil }
        // A pause after "Q4" isn't a new item: "Q4, metrics" is "Q4 metrics".
        let rest = replace(String(sentence.dropFirst(lead.count)), #"\b(Q[1-4]), (?!and\b|or\b|as well\b|Q[1-4]\b)"#) { $0[1] + " " }
        var parts = rest.components(separatedBy: ", ").map(trimmed)
        let joiner = #"(?i)^(?:and also|and then|and|or|as well as|plus|also)\s+"#
        guard let tail = parts.last else { return nil }
        if first(tail, joiner) == nil {
            // "a, b and c": the last two share a comma.
            guard let and = tail.range(of: #"\s+(?:and|or|as well as)\s+"#, options: .regularExpression) else { return nil }
            parts.removeLast()
            parts += [String(tail[..<and.lowerBound]), String(tail[and.upperBound...])]
        }
        let items = parts.map { trimmed(replace($0, joiner) { _ in "" }) }.filter { !$0.isEmpty }
        guard items.count >= 3, items.allSatisfy({ $0.split(separator: " ").count <= 10 }) else { return nil }

        // The list gets a sentence of its own when it was tacked onto another.
        var before: String?
        var intro = trimmed(lead).trimmingCharacters(in: CharacterSet(charactersIn: ",:"))
        if let own = intro.range(of: #"(?i),?\s+(?:and|so|but)\s+(?=(?:a few|a couple|some|several|the|our|my|your|these|here are|there are)\b(?!.*\b(?:and|so|but)\s+(?:a few|a couple|some|several|the|our|my|your|these|here are|there are)\b))"#, options: .regularExpression) {
            let left = String(intro[..<own.lowerBound])
            if left.split(separator: " ").count >= 6, hasVerb(left) {
                before = left + "."
                intro = capitalized(String(intro[own.upperBound...]))
            }
        }
        return (before, bullets(intro, items.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }))
    }

    /// Long spoken sentences chained with "and": "…this week's proposal and we
    /// will be presenting…" becomes two. Only where both halves stand alone.
    private static func splitRunOns(_ text: String) -> String {
        text.components(separatedBy: "\n").map { line in
            guard !line.hasPrefix("• ") else { return line }
            return sentences(line).flatMap(splitRunOn).joined(separator: " ")
        }.joined(separator: "\n")
    }

    private static func splitRunOn(_ sentence: String) -> [String] {
        guard sentence.split(separator: " ").count >= 24, !sentence.hasSuffix("?"),
              let regex = try? NSRegularExpression(pattern: #",?\s+and\s+(?:then\s+)?(?=(?:I|we|you|they|he|she|it|there)(?:['’](?:m|ll|re|ve|d|s))?\s)"#)
        else { return [sentence] }
        let source = sentence as NSString
        for match in regex.matches(in: sentence, range: NSRange(location: 0, length: source.length)) {
            let left = source.substring(to: match.range.location)
            let right = source.substring(from: match.range.location + match.range.length)
            // "Make sure that A and we…", "if A and we…": the halves belong together.
            let tied = first(left, #"(?i)\b(?:that|if|when|whenever|once|until|unless|while|because|since|whether|make sure|ensure|between|both|hope|think|know|believe)\b"#) != nil
            guard !tied, left.split(separator: " ").count >= 6, right.split(separator: " ").count >= 6,
                  hasVerb(left), hasVerb(right) else { continue }
            return [left + "."] + splitRunOn(capitalized(right))
        }
        return [sentence]
    }

    private static func hasVerb(_ text: String) -> Bool {
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = text
        return tagger.tags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .lexicalClass,
                           options: [.omitWhitespace, .omitPunctuation]).contains { $0.0 == .verb }
    }

    private static func formatSignOff(_ text: String) -> String {
        let t = trimmed(text)
        guard let phrase = first(t, "^" + farewell).map(capitalized)
        else { return t }
        let name = String(t.dropFirst(phrase.count)).trimmingCharacters(in: CharacterSet(charactersIn: " ,.!"))
        return name.isEmpty ? capitalized(t) : phrase + ",\n" + name
    }

    // MARK: - Helpers

    static func sentences(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        return tokenizer.tokens(for: text.startIndex..<text.endIndex)
            .map { trimmed(String(text[$0])) }.filter { !$0.isEmpty }
    }

    private static func listItem(_ text: String) -> String {
        let t = capitalized(trimmed(text))
        let isShort = t.split(separator: " ").count <= 8
        return isShort && (t.hasSuffix(".") || t.hasSuffix(",")) ? String(t.dropLast()) : t
    }

    private static func withColon(_ line: String) -> String {
        guard let mark = line.last, ".,".contains(mark) else {
            return line.last.map { $0.isLetter || $0.isNumber } == true ? line + ":" : line
        }
        return line.dropLast() + ":"
    }

    private static func key(_ word: String) -> String {
        word.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" }
    }
    /// "Hi Sarah," keeps its comma even when an "um" follows it.
    private static func isGreeting(_ words: [String]) -> Bool {
        words.count <= 4 && !words.dropLast().contains { $0.hasSuffix(",") } && ["hi", "hey", "hello", "dear", "good"].contains(key(words[0]))
    }
    /// "metrics, hiring, uh, the budget": that last comma separates items.
    private static func isListing(_ words: [String]) -> Bool {
        for i in words.indices.dropLast().suffix(4).reversed() {
            if endsSentence(words[i]) { return false }
            if words[i].hasSuffix(",") { return !isGreeting(Array(words[...i])) && !["so", "well", "okay", "ok", "also"].contains(key(words[i])) }
        }
        return false
    }
    static func endsSentence(_ word: String) -> Bool { word.last.map { ".?!".contains($0) } ?? false }
    private static func trimmingComma(_ word: String) -> String { word.hasSuffix(",") ? String(word.dropLast()) : word }
    private static func capitalized(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }
    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private static func first(_ text: String, _ pattern: String) -> String? {
        text.range(of: pattern, options: .regularExpression).map { String(text[$0]) }
    }

    /// Regex replace where the replacement is built from the match's groups.
    private static func replace(_ text: String, _ pattern: String, _ build: ([String]) -> String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let source = text as NSString
        let out = NSMutableString(string: text)
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)).reversed() {
            let groups = (0..<match.numberOfRanges).map {
                match.range(at: $0).location == NSNotFound ? "" : source.substring(with: match.range(at: $0))
            }
            out.replaceCharacters(in: match.range, with: build(groups))
        }
        return out as String
    }
}
