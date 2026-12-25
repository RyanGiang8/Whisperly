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

    func begin() {
        typed = ""
        canRevise = true
        targetApp = NSWorkspace.shared.frontmostApplication?.processIdentifier
        spot = findSpot()
        monitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown]
        ) { [weak self] event in
            guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Self.tag else { return }
            MainActor.assumeIsolated { self?.canRevise = false }
        }
    }

    func end() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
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
        if let before = Self.characterBeforeCursor() { return judge(before) }
        // The app doesn't say what's before the cursor. If you've done nothing
        // since the last dictation, the cursor is still at the end of it.
        guard let last = lastFinish, last.app == targetApp else { return .fresh }
        let since = Date().timeIntervalSince(last.time)
        let acted = [CGEventType.keyDown, .leftMouseDown, .rightMouseDown].contains {
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < since
        }
        return acted ? .fresh : judge(last.text.last)
    }

    /// `.some(nil)` means the cursor is at the very start; `nil` means unknown.
    private static func characterBeforeCursor() -> Character?? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.25)
        var value: CFTypeRef?
        var range = CFRange()
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        guard range.location > 0 else { return .some(nil) }
        var previous = CFRange(location: range.location - 1, length: 1)
        var text: CFTypeRef?
        guard let parameter = AXValueCreate(.cfRange, &previous),
              AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                         parameter, &text) == .success,
              let character = (text as? String)?.first else { return nil }
        return .some(character)
    }

    /// Still in the app where dictation started?
    var isOnTarget: Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == targetApp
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

    /// Like `update`, but for text with line breaks. Those are pasted, since
    /// pressing Return would send the message in most chat apps.
    @discardableResult
    func replace(with newText: String) -> Bool {
        let text = fitted(newText)
        guard isOnTarget else { return false }
        var shared = typed.commonPrefix(with: text, options: .literal)
        // Paste from the start of a word: some apps drop leading blank lines.
        if shared.count < text.count {
            shared = shared.lastIndex(where: \.isWhitespace).map { String(shared[...$0]) } ?? ""
        }
        let deletions = typed.count - shared.count
        guard deletions == 0 || canRevise else { return false }
        let addition = String(text.dropFirst(shared.count))
        typed = text
        Self.queue.async {
            Self.send(deletions: deletions, insert: "")
            guard !addition.isEmpty else { return }
            DispatchQueue.main.async {
                // Give the app time to work through the deletions first.
                Paster.paste(addition, restoreAfter: 0.6 + Double(deletions) * 0.003)
            }
        }
        return true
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

    private nonisolated static func press(_ key: CGKeyCode, characters: [UInt16]? = nil,
                                          source: CGEventSource?) {
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { continue }
            event.flags = []
            event.setIntegerValueField(.eventSourceUserData, value: tag)
            if let characters {
                event.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: characters)
            }
            event.post(tap: .cgSessionEventTap)
        }
        usleep(2000)   // some apps drop keys that arrive in one burst
    }
}
