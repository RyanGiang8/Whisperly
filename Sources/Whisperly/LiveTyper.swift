import AppKit

/// Types text at the cursor while you're still speaking, and goes back to
/// fix words if the final pass heard them differently.
@MainActor
final class LiveTyper {
    /// What has been typed so far in this dictation.
    private(set) var typed = ""

    private var targetApp: pid_t?
    private var monitor: Any?
    /// False once you click or type yourself: the cursor may have moved, so
    /// deleting backwards could eat the wrong text.
    private var canRevise = true

    private static let queue = DispatchQueue(label: "whisperly.typing", qos: .userInteractive)
    /// Marks our own key events so the monitor can ignore them.
    private nonisolated static let tag: Int64 = 0x57_48_53_50

    /// Where the cursor was when dictation started.
    private enum Spot { case fresh, afterSentence, midSentence }
    private var spot = Spot.fresh
    private var lastFinish: (app: pid_t?, time: Date, text: String)?
    /// The text field being typed into and where the cursor started, when the
    /// app shares that. Lets us check what's really on screen at the end.
    private var field: AXUIElement?
    private var start: Int?
    /// The Fn (Globe) key can send ordinary key presses of its own.
    private nonisolated static let fnKeys: Set<Int64> = [63, 179]

    /// Called when you fixed a word after dictating it.
    var onCorrection: ((_ heard: String, _ word: String) -> Void)?
    /// The last dictation, watched briefly for corrections.
    private var review: (field: AXUIElement, start: Int, typed: String, seen: String)?
    private var reviewTask: Task<Void, Never>?

    func begin() {
        finishReview()
        typed = ""
        canRevise = true
        targetApp = NSWorkspace.shared.frontmostApplication?.processIdentifier
        field = Self.focusedField()
        start = field.flatMap(Self.selection).map(\.location)
        spot = findSpot()
        monitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown]
        ) { [weak self] event in
            guard let cg = event.cgEvent, cg.getIntegerValueField(.eventSourceUserData) != Self.tag else { return }
            if event.type == .keyDown, Self.fnKeys.contains(cg.getIntegerValueField(.keyboardEventKeycode)) { return }
            MainActor.assumeIsolated { self?.canRevise = false }
        }
    }

    func end() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        startReview()
        field = nil
        if !typed.isEmpty { lastFinish = (targetApp, Date(), typed) }
    }

    /// Adds the space that separates this dictation from the text before it,
    /// and drops the opening capital when it carries on a sentence.
    func fitted(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        switch spot {
        case .fresh: return text
        case .afterSentence: return " " + text
        case .midSentence: return " " + TextTidier.continuing(text)
        }
    }

    private func findSpot() -> Spot {
        func judge(_ before: Character?) -> Spot {
            guard let before, !before.isWhitespace, !"([{\"'“‘/@#$".contains(before) else { return .fresh }
            return ".?!:;)”\"".contains(before) ? .afterSentence : .midSentence
        }
        if let field, let start {
            if start == 0 { return .fresh }
            if let before = Self.string(in: field, CFRange(location: start - 1, length: 1))?.first { return judge(before) }
        }
        // The app doesn't say what's before the cursor. If you've done nothing
        // since the last dictation, the cursor is still at the end of it.
        guard let last = lastFinish, last.app == targetApp else { return .fresh }
        let since = Date().timeIntervalSince(last.time)
        let acted = [CGEventType.keyDown, .leftMouseDown, .rightMouseDown].contains {
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < since
        }
        return acted ? .fresh : judge(last.text.last)
    }

    // MARK: - Noticing corrections

    /// For a minute and a half, keep an eye on the text just typed (and only
    /// that text) in case you fix a name.
    private func startReview() {
        guard Vocabulary.shared.learns, let field, let start, !typed.isEmpty, isOnTarget else { return }
        review = (field, start, typed, typed)
        reviewTask = Task { [weak self] in
            var previous = ""
            for _ in 0..<90 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, let review = self.review else { return }
                let total = Self.count(review.field) ?? 0
                let length = min(review.typed.utf16.count + 40, total - review.start)
                // Sent, cleared or closed: judge the last version we saw.
                guard length > 0, let now = Self.string(in: review.field, CFRange(location: review.start, length: length)) else { break }
                // Unchanged for a second, so not halfway through a word.
                if now == previous { self.review?.seen = now }
                previous = now
            }
            guard !Task.isCancelled else { return }
            self?.finishReview()
        }
    }

    private func finishReview() {
        reviewTask?.cancel()
        reviewTask = nil
        guard let done = review else { return }
        review = nil
        for fix in Vocabulary.corrections(from: Self.plain(done.typed), to: Self.plain(done.seen)) {
            onCorrection?(fix.heard, fix.word)
        }
    }

    private static func count(_ element: AXUIElement) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &value) == .success else { return nil }
        return value as? Int
    }

    // MARK: - Reading the text field

    private static func focusedField() -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.25)
        return element
    }

    private static func selection(_ element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        var range = CFRange()
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    private static func string(in element: AXUIElement, _ range: CFRange) -> String? {
        var range = range
        var text: CFTypeRef?
        guard let parameter = AXValueCreate(.cfRange, &range),
              AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                         parameter, &text) == .success else { return nil }
        return text as? String
    }

    private static func select(_ range: CFRange, in element: AXUIElement) -> Bool {
        var range = range
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    /// What this dictation looks like on screen, from where it started to the
    /// cursor. `nil` if the app doesn't say.
    private func shown() -> String? {
        guard let field, let start, let now = Self.focusedField(), CFEqual(now, field),
              let cursor = Self.selection(field), cursor.length == 0,
              cursor.location >= start, cursor.location - start < 20_000 else { return nil }
        return cursor.location == start ? "" : Self.string(in: field, CFRange(location: start, length: cursor.location - start))
    }

    /// Apps swap in curly quotes and the like as you type.
    private static func plain(_ text: String) -> String {
        var out = text
        for (fancy, simple) in [("’", "'"), ("‘", "'"), ("“", "\""), ("”", "\""), ("\u{00A0}", " "), ("…", "...")] {
            out = out.replacingOccurrences(of: fancy, with: simple)
        }
        return out
    }

    /// Is `screen` our typed text, give or take a word the app dropped or
    /// autocorrected? Strict about the end, so text you added is never lost.
    private static func matches(_ screen: String, _ typed: String) -> Bool {
        let a = plain(screen), b = plain(typed)
        if a == b { return true }
        guard a.count <= b.count + 3, a.suffix(6) == b.suffix(6) else { return false }
        let words = b.split(separator: " ")
        let seen = Set(a.split(separator: " "))
        return Double(words.filter(seen.contains).count) >= Double(words.count) * 0.8
    }

    /// Still in the app where dictation started?
    var isOnTarget: Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == targetApp
    }

    /// Is there a text box waiting for typing, in whichever app is in front?
    var isInTextBox: Bool { Self.focusedField().map(Self.takesText) ?? false }

    /// Can words be typed here as they're spoken? Many apps don't say what's
    /// focused; those are fine to type in. Only a clear no rules it out.
    var canTypeLive: Bool { field.map(Self.takesText) ?? true }

    private static func takesText(_ field: AXUIElement) -> Bool {
        func read(_ name: String) -> String? {
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(field, name as CFString, &value)
            return value as? String
        }
        return [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(read(kAXRoleAttribute))
            && read(kAXSubroleAttribute) != kAXSecureTextFieldSubrole
    }

    /// Make the text at the cursor read `text`, touching as little as
    /// possible. Returns false if it couldn't be done safely.
    @discardableResult
    func update(to newText: String) -> Bool {
        let text = fitted(newText)
        guard text != typed else { return true }
        guard isOnTarget else { return false }
        let shared = typed.commonPrefix(with: text, options: .literal)
        let deletions = typed.count - shared.count
        guard deletions == 0 || canRevise else { return false }
        let addition = String(text.dropFirst(shared.count))
        typed = text
        Self.queue.async { Self.send(deletions: deletions, insert: addition) }
        return true
    }

    /// Types whatever comes after the words already there and changes nothing
    /// else, so a long message never disappears while an early word is fixed.
    func add(_ words: [String]) -> Bool {
        guard !typed.isEmpty else { return update(to: words.joined(separator: " ")) }
        guard isOnTarget, canRevise else { return false }
        let rest = words.dropFirst(typed.split(separator: " ").count)
        guard !rest.isEmpty else { return true }
        let addition = " " + rest.joined(separator: " ")
        typed += addition
        Self.queue.async { Self.send(deletions: 0, insert: addition) }
        return true
    }

    /// Waits for the typing to go out. False if you were switching apps, since
    /// some of it may have missed.
    func arrived() async -> Bool {
        await withCheckedContinuation { done in Self.queue.async { done.resume() } }
        return isOnTarget && !Paster.isKeyHeld
    }

    /// The last step: swap what was typed live for the finished text. Checks
    /// the screen first, so a stray key press or a word the app dropped can't
    /// stop it. Text with line breaks is pasted, since pressing Return would
    /// send the message in most chat apps.
    func finish(with newText: String) async -> Bool {
        let text = fitted(newText)
        await withCheckedContinuation { done in Self.queue.async { done.resume() } }

        // Give the app a moment to show the last few letters.
        var screen: String?
        for _ in 0..<12 {
            screen = shown()
            guard let now = screen, !Self.matches(now, typed) || Self.plain(now) != Self.plain(typed) else { break }
            try? await Task.sleep(for: .milliseconds(40))
        }
        guard isOnTarget else { return false }
        let verified = screen.map { Self.matches($0, typed) } ?? false
        guard verified || canRevise || typed.isEmpty else { return false }

        let current = verified ? screen! : typed
        guard Self.plain(current) != Self.plain(text) else { typed = text; return true }
        var shared = current.commonPrefix(with: text, options: .literal)
        let breaks = text.contains("\n")
        // Paste from the start of a word: some apps drop leading blank lines.
        if breaks, shared.count < text.count {
            shared = shared.lastIndex(where: \.isWhitespace).map { String(shared[...$0]) } ?? ""
        }
        let old = String(current.dropFirst(shared.count))
        let addition = String(text.dropFirst(shared.count))
        typed = text

        // Select the old text and replace it in one go where the app allows
        // it; otherwise delete backwards.
        let selected = verified && !old.isEmpty && !addition.isEmpty && selectTail(old)
        let deletions = selected ? 0 : old.count
        // A small fix is quicker typed. A long one is swapped in one go, so the
        // message never leaves the screen. Terminals can't select with keys.
        let small = max(old.count, addition.count) < 40 || !allowsLineBreaks
        if !current.isEmpty, addition.isEmpty || (!breaks && small) {
            Self.queue.async { Self.send(deletions: deletions, insert: addition) }
            return true
        }
        await withCheckedContinuation { done in
            Self.queue.async {
                for _ in 0..<deletions { Self.press(123, flags: .maskShift, source: CGEventSource(stateID: .privateState)) }
                done.resume()
            }
        }
        let landed = await Paster.paste(addition, restoreAfter: 0.6 + Double(deletions) * 0.003,
                                        patience: 2 + Double(deletions) * 0.01)
        if !landed { typed = "" }
        return landed
    }

    /// Selects `tail`, the text just before the cursor. Puts the cursor back
    /// if the app selected anything else.
    private func selectTail(_ tail: String) -> Bool {
        guard let field, let cursor = Self.selection(field), cursor.length == 0 else { return false }
        let length = tail.utf16.count
        guard cursor.location >= length,
              Self.select(CFRange(location: cursor.location - length, length: length), in: field) else { return false }
        if let now = Self.selection(field), now.length == length, now.location == cursor.location - length,
           Self.string(in: field, now) == tail { return true }
        _ = Self.select(cursor, in: field)
        return false
    }

    /// In a terminal a line break runs the command, so text stays on one line.
    var allowsLineBreaks: Bool {
        let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable",
                                      "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty"]
        return !terminals.contains(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
    }

    // MARK: - Key events

    private nonisolated static func send(deletions: Int, insert text: String) {
        // A private source plus explicitly empty flags: Fn is physically held
        // down, and Fn+Delete or Fn+A would mean something else entirely.
        let source = CGEventSource(stateID: .privateState)
        for _ in 0..<deletions { press(51, source: source) }

        // Key events carry at most ~20 UTF-16 units; never split a character.
        var chunk: [UInt16] = []
        for character in text {
            let units = Array(String(character).utf16)
            if chunk.count + units.count > 16 {
                press(0, characters: chunk, source: source)
                chunk = []
            }
            chunk += units
        }
        if !chunk.isEmpty { press(0, characters: chunk, source: source) }
    }

    private nonisolated static func press(_ key: CGKeyCode, characters: [UInt16]? = nil, flags: CGEventFlags = [],
                                          source: CGEventSource?) {
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { continue }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: tag)
            if let characters {
                event.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: characters)
            }
            event.post(tap: .cgSessionEventTap)
        }
        usleep(2000)   // some apps drop keys that arrive in one burst
    }
}
