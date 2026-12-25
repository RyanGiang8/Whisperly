import AppKit
import ServiceManagement
import SwiftUI

/// Thread-safe "first caller wins" flag, used by the transcription timeout.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let recorder = AudioRecorder()
    private let transcriber = Transcriber()
    private let hotkey = HotkeyManager()
    private let overlay = OverlayPanel()
    private let speech = SpeechPreview()
    private var gaps: [(from: Int, to: Int)] = []   // real pauses you've since talked past
    private var rough: [String] = []    // its latest guess, tidied
    private var quickWords = false      // the preview is getting words from macOS

    private var history: [String] = []
    private var modelReady = false
    private var busy = false
    private var learned: String?
    private var wordsWindow: NSWindow?

    // Live dictation state for the recording in progress.
    private let typer = LiveTyper()
    private var live = LiveTranscript()
    private var liveOffset = 0          // samples already finalized
    private var liveTask: Task<Void, Never>?
    private var names: [String] = []    // from your list, that this dictation may mention

    // Knowing when you've stopped talking, so the last pass can start before
    // you let go of Fn and the text is ready sooner.
    private var loudest: Float = 0
    private var lastVoice = 0           // sample where speech was last heard
    private var passEnd = 0             // sample the newest pass reads up to
    private var passNames: [String] = []
    private var passStop: Transcriber.Stop?
    private var passDone = true
    private var restarted = 0           // sample where a pass was last started over
    private var ending: (upTo: Int, names: [String], text: String)?

    /// Menu toggle. Off = the finished text lands all at once on release.
    private var typesLive: Bool {
        get { UserDefaults.standard.object(forKey: "typeWhileSpeaking") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "typeWhileSpeaking") }
    }

    /// Menu toggle. Drops filler words and adds paragraphs and lists.
    private var tidiesText: Bool {
        get { UserDefaults.standard.object(forKey: "tidyText") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "tidyText") }
    }

    private var selectedModel: String {
        get { UserDefaults.standard.string(forKey: "model") ?? Transcriber.defaultModel }
        set { UserDefaults.standard.set(newValue, forKey: "model") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        enableLoginItemOnce()
        setupStatusItem()

        let axTrusted = HotkeyManager.ensureAccessibilityPermission()
        if !axTrusted {
            setStatus("Grant Accessibility, then relaunch", symbol: "exclamationmark.triangle")
        }

        AudioRecorder.requestPermission { granted in
            if !granted {
                self.setStatus("Microphone access denied", symbol: "mic.slash")
            }
            SpeechPreview.requestPermission()
        }
        speech.onWords = { [weak self] words in
            guard let self, self.recorder.isRecording else { return }
            self.quickWords = true
            self.show(words)
        }

        recorder.onLevel = { [weak self] rms in
            // Perceptual-ish scaling so quiet speech still moves the bars.
            let level = CGFloat(min(1.0, pow(Double(rms) * 14.0, 0.55)))
            self?.overlay.pushLevel(level)
            self?.followVoice(rms)
        }

        typer.onCorrection = { [weak self] heard, word in
            Vocabulary.shared.learn(heard: heard, word: word)
            self?.learned = word
            self?.rebuildMenu()
        }

        hotkey.onPress = { [weak self] in self?.startDictation() }
        hotkey.onRelease = { [weak self] in self?.finishDictation() }
        hotkey.start()

        loadModel(selectedModel)
    }

    /// Turns on "Start at Login" the first time the app runs from a given
    /// location (e.g. after moving it into /Applications), re-pointing the
    /// login item at this copy. Unticking it in the menu later is respected.
    private func enableLoginItemOnce() {
        let key = "loginItemPath"
        let path = Bundle.main.bundlePath
        let stored = UserDefaults.standard.string(forKey: key)
        guard stored != path else { return }
        if stored == nil || SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
            try? SMAppService.mainApp.register()
        }
        if SMAppService.mainApp.status == .enabled {
            UserDefaults.standard.set(path, forKey: key)
        }
    }

    /// Double-clicking the app in Finder while it's running lands here —
    /// there's no window, so show a status popup for feedback.
    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows flag: Bool) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Whisperly is running"
        alert.informativeText = """
            Status: \(statusText)

            Hold the Fn (🌐) key anywhere and speak — \
            the words appear where your cursor is. \
            The bars icon in the menu bar has history and settings.
            """
        alert.addButton(withTitle: "OK")
        alert.runModal()
        return false
    }

    // MARK: - Model

    private func loadModel(_ model: String) {
        modelReady = false
        setStatus("Loading model…")
        Task {
            do {
                try await transcriber.load(model: model)
                self.modelReady = true
                self.setStatus("Ready — hold Fn to dictate")
            } catch {
                self.setStatus("Model failed: \(error.localizedDescription)", symbol: "xmark.circle")
            }
        }
    }

    // MARK: - Dictation flow

    private func startDictation() {
        guard modelReady, !busy, !recorder.isRecording else { return }
        do {
            (loudest, lastVoice, passEnd, restarted, ending, gaps) = (0, 0, 0, 0, nil, [])
            (quickWords, rough) = (false, [])
            recorder.onSamples = speech.start(names: Vocabulary.shared.words)
            try recorder.start()
            overlay.showRecording()
            setStatus("Listening…")
            startLivePasses()
        } catch {
            speech.stop()
            overlay.hide()
            setStatus("Mic error: \(error.localizedDescription)", symbol: "mic.slash")
        }
    }

    private func followVoice(_ rms: Float) {
        guard recorder.isRecording else { return }
        let now = recorder.sampleCount
        loudest = max(loudest * 0.9985, rms)
        if rms > max(0.003, loudest * 0.07) {
            if lastVoice > 0, now - lastVoice > 6400 { gaps.append((lastVoice, now)) }
            lastVoice = now
        } else if !quickWords, now - lastVoice > 4000, passEnd < lastVoice, !live.latest.isEmpty, now - restarted > 32000 {
            // You've paused and this pass missed your last words: start over
            // with all of them.
            restarted = now
            passStop?.set()
        }
    }

    /// Words from the pass still running, so they reach the glass sooner.
    private func glimpse(_ words: [String], from pass: Transcriber.Stop, tidy: Bool) {
        guard !quickWords, recorder.isRecording, passStop === pass, !pass.isSet, !passDone else { return }
        let preview = live.preview(reading: tidied(words, tidy))
        if preview.count > live.latest.count { overlay.setText(preview) }
    }

    /// Words from macOS's own engine, given the same names and tidying.
    private func show(_ words: [String]) {
        rough = tidied(words, tidiesText)
        overlay.setText(live.improving(rough))
    }

    /// You finished a sentence, paused, and carried on: keep that sentence and
    /// only listen from the pause, so the last pass has very little to read.
    private func lockAtPause() {
        guard let last = ending, last.names == names,
              let gap = gaps.last(where: { last.upTo >= $0.from && last.upTo <= $0.to }),
              TextTidier.endsSentence(last.text) else { return }
        // Whisper likes to end on a full stop even if you only hesitated. The
        // other engine has heard what came next, so it has to agree.
        let count = live.latest.count
        guard rough.indices.contains(where: { abs($0 + 1 - count) <= 1 && $0 + 1 < rough.count
                                              && TextTidier.endsSentence(rough[$0]) }) else { return }
        live.freezeAll()
        liveOffset = max(gap.from + 1600, gap.to - 8000)
        ending = nil
        gaps.removeAll { $0.to <= gap.to }
    }

    private func tidied(_ words: [String], _ tidy: Bool) -> [String] {
        let fixed = Vocabulary.shared.fix(words)
        return tidy ? TextTidier.clean(fixed.joined(separator: " ")).split(separator: " ").map(String.init) : fixed
    }

    /// Did a pass that read this far hear everything you said?
    private func heardAll(upTo end: Int, names used: [String]) -> Bool {
        end >= lastVoice && used == names
    }

    /// While Fn is held, keep re-reading the audio: the words so far show in
    /// the glass above the pill (and get typed, if you've turned that on).
    private func startLivePasses() {
        live = LiveTranscript()
        liveOffset = 0
        names = []
        typer.begin()
        let typing = typesLive && AXIsProcessTrusted()
        let tidying = tidiesText

        liveTask = Task {
            var lastCount = 0
            while !Task.isCancelled, self.recorder.isRecording {
                if self.quickWords, !typing { self.lockAtPause() }
                let samples = self.recorder.snapshotSamples(from: self.liveOffset)
                // Wait for the first words, then for a little new audio. When
                // macOS is feeding the glass, only read at pauses, so Whisper
                // is free the moment you let go.
                let end = self.liveOffset + samples.count, fresh = abs(samples.count - lastCount)
                let paused = end - self.lastVoice > 2400 && self.passEnd < self.lastVoice
                guard samples.count > 11000,
                      self.quickWords && !typing ? paused || fresh > 5 * 16000 : fresh > 4000 else {
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    continue
                }
                lastCount = samples.count
                let stop = Transcriber.Stop()
                let used = self.names
                (self.passEnd, self.passNames, self.passStop) = (end, used, stop)
                self.passDone = false
                guard let pieces = try? await self.transcriber.pieces(
                    samples: samples, live: true, names: used, stop: stop,
                    onWords: { words in
                        Task { @MainActor in self.glimpse(words, from: stop, tidy: tidying) }
                    }),
                      !Task.isCancelled, !stop.isSet else {
                    lastCount = 0
                    continue
                }

                self.passDone = true
                self.listenFor(pieces.flatMap(\.words))
                let heard = pieces.map { Vocabulary.shared.fix($0.words) }
                self.live.ingest(pieces: heard, tidy: tidying)
                if !self.quickWords, self.recorder.isRecording { self.overlay.setText(self.live.latest) }
                if typing, self.recorder.isRecording {
                    self.typer.update(to: self.live.confirmed.joined(separator: " "))
                }

                var left = pieces[...]
                // Long dictation: lock in finished sentences so each pass
                // only re-reads recent audio and stays quick.
                if samples.count > 4 * 16000 {
                    if let count = self.live.freezeFinished(pieces: heard, tidy: tidying,
                                                            force: samples.count > 18 * 16000,
                                                            trusting: self.quickWords && !typing && pieces.allSatisfy(\.sure)) {
                        self.liveOffset += pieces[count - 1].endSample
                        left = pieces[count...]
                        lastCount = 0
                    }
                }
                self.ending = left.allSatisfy(\.sure)
                    ? (end, used, left.flatMap(\.words).joined(separator: " ")) : nil
            }
        }
    }

    private func listenFor(_ words: [String]) {
        for name in Vocabulary.shared.hints(for: words) where !names.contains(name) && names.count < 6 { names.append(name) }
    }

    private func finishDictation() {
        guard recorder.isRecording else { return }
        let samples = recorder.stop()
        speech.stop()
        // Pill goes away the moment Fn is released.
        overlay.hide()
        // Already have all your words, or the pass running now will? Use that.
        // Otherwise drop it and make way for the final one.
        let have = ending.map { !$0.text.isEmpty && heardAll(upTo: $0.upTo, names: $0.names) } ?? false
        if have || !heardAll(upTo: passEnd, names: passNames) {
            passStop?.set()
            liveTask?.cancel()
        }
        guard samples.count > 8000 else {
            passStop?.set()
            liveTask?.cancel()
            typer.end()
            setStatus("Ready — hold Fn to dictate")
            return
        }

        busy = true
        setStatus("Transcribing…")
        Task {
            defer {
                self.typer.end()
                self.busy = false
            }
            do {
                await self.liveTask?.value     // the model runs one pass at a time
                let ending: String
                if let last = self.ending, !last.text.isEmpty, self.heardAll(upTo: last.upTo, names: last.names) {
                    ending = last.text
                } else {
                    let rest = Array(samples.dropFirst(self.liveOffset))
                    let transcriber = self.transcriber
                    let names = self.names
                    ending = try await Self.withTimeout(seconds: 45) {
                        try await transcriber.transcribe(samples: rest, names: names)
                    }
                }
                var text = Vocabulary.shared.fix(self.live.finished(with: ending))
                if self.tidiesText {
                    text = self.typer.allowsLineBreaks ? TextTidier.tidy(text) : TextTidier.clean(text)
                }
                await self.deliver(text)
            } catch {
                self.setStatus("Transcribe failed: \(error.localizedDescription)", symbol: "xmark.circle")
            }
        }
    }

    /// Put the final text at the cursor, finishing or correcting whatever
    /// was typed live.
    private func deliver(_ text: String) async {
        let ready = "Ready — hold Fn to dictate"
        guard !text.isEmpty || !typer.typed.isEmpty else {
            setStatus(ready)
            return
        }
        if !text.isEmpty { addToHistory(text) }

        if !AXIsProcessTrusted() {
            // Can't send keys without Accessibility — leave the text on the
            // clipboard instead.
            Paster.copyOnly(text)
            setStatus("Copied — press ⌘V (grant Accessibility for auto-paste)",
                      symbol: "exclamationmark.triangle")
            _ = HotkeyManager.ensureAccessibilityPermission()
        } else if typer.typed.isEmpty, !typer.isOnTarget {
            Paster.paste(text)
            setStatus(ready)
        } else if await typer.finish(with: text) {
            setStatus(ready)
        } else {
            // You clicked or switched apps mid-sentence, so fixing the typed
            // text isn't safe. Hand over the full version instead.
            Paster.copyOnly(text)
            setStatus("Full text copied — press ⌘V", symbol: "doc.on.clipboard")
        }
    }

    /// Gives up waiting after `seconds` so the overlay can never hang forever.
    nonisolated private static func withTimeout<T: Sendable>(
        seconds: Double,
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        // Unstructured on purpose: a task group would still wait for a hung
        // model call before returning. Whichever side finishes first wins.
        let once = OnceFlag()
        return try await withCheckedThrowingContinuation { cont in
            Task {
                do {
                    let value = try await work()
                    if once.claim() { cont.resume(returning: value) }
                } catch {
                    if once.claim() { cont.resume(throwing: error) }
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if once.claim() {
                    cont.resume(throwing: NSError(
                        domain: "Whisperly", code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "took too long — try again"]))
                }
            }
        }
    }

    private func addToHistory(_ text: String) {
        history.insert(text, at: 0)
        if history.count > 10 { history.removeLast() }
        rebuildMenu()
    }

    // MARK: - Menu bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = Self.barsIcon("Whisperly")
        rebuildMenu()
    }

    private var statusText = "Starting…"

    /// `symbol` replaces the voice bars when something needs your attention.
    private func setStatus(_ text: String, symbol: String? = nil) {
        statusText = text
        statusItem.button?.image = symbol.map { NSImage(systemSymbolName: $0, accessibilityDescription: text) }
            ?? Self.barsIcon(text)
        rebuildMenu()
    }

    /// The logo's uneven bars, sized for the menu bar.
    private static func barsIcon(_ description: String) -> NSImage {
        let bars: [CGFloat] = [0.31, 0.61, 1, 0.51, 0.83, 0.36]
        let size = NSSize(width: 14, height: 13), bar: CGFloat = 1.6, step: CGFloat = 2.45
        let icon = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setFill()
            let left = (size.width - step * CGFloat(bars.count - 1) - bar) / 2
            for (i, h) in bars.enumerated() {
                let rect = NSRect(x: left + CGFloat(i) * step, y: size.height * (1 - h) / 2, width: bar, height: size.height * h)
                NSBezierPath(roundedRect: rect, xRadius: bar / 2, yRadius: bar / 2).fill()
            }
            return true
        }
        icon.isTemplate = true
        icon.accessibilityDescription = description
        return icon
    }

    private func rebuildMenu() {
        let menu = NSMenu()

        let status = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        if history.isEmpty {
            let empty = NSMenuItem(title: "No transcripts yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            let header = NSMenuItem(title: "Recent (click to copy)", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for (i, text) in history.enumerated() {
                let title = text.count > 60 ? String(text.prefix(60)) + "…" : text
                let item = NSMenuItem(title: title,
                                      action: #selector(copyHistoryItem(_:)),
                                      keyEquivalent: "")
                item.target = self
                item.tag = i
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        let modelMenu = NSMenu()
        for model in Transcriber.availableModels {
            let name = model.replacingOccurrences(of: "openai_whisper-", with: "")
            let item = NSMenuItem(title: name,
                                  action: #selector(pickModel(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = model
            item.state = (model == selectedModel) ? .on : .off
            modelMenu.addItem(item)
        }
        let modelItem = NSMenuItem(title: "Model", action: nil, keyEquivalent: "")
        modelItem.submenu = modelMenu
        menu.addItem(modelItem)

        let liveItem = NSMenuItem(title: "Type While Speaking",
                                  action: #selector(toggleLive(_:)),
                                  keyEquivalent: "")
        liveItem.target = self
        liveItem.state = typesLive ? .on : .off
        menu.addItem(liveItem)

        let tidyItem = NSMenuItem(title: "Tidy Up Text",
                                  action: #selector(toggleTidy(_:)),
                                  keyEquivalent: "")
        tidyItem.target = self
        tidyItem.state = tidiesText ? .on : .off
        menu.addItem(tidyItem)

        let words = NSMenuItem(title: "Names & Words…",
                               action: #selector(showWords),
                               keyEquivalent: "")
        words.target = self
        menu.addItem(words)
        if let learned {
            let note = NSMenuItem(title: "Learned “\(learned)”", action: nil, keyEquivalent: "")
            note.isEnabled = false
            note.indentationLevel = 1
            menu.addItem(note)
        }

        let login = NSMenuItem(title: "Start at Login",
                               action: #selector(toggleLogin(_:)),
                               keyEquivalent: "")
        login.target = self
        login.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        let restart = NSMenuItem(title: "Restart Whisperly",
                                 action: #selector(restartApp),
                                 keyEquivalent: "r")
        restart.target = self
        menu.addItem(restart)
        let quit = NSMenuItem(title: "Quit Whisperly",
                              action: #selector(NSApplication.terminate(_:)),
                              keyEquivalent: "q")
        menu.addItem(quit)

        statusItem.menu = menu
    }

    @objc private func copyHistoryItem(_ sender: NSMenuItem) {
        guard sender.tag < history.count else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(history[sender.tag], forType: .string)
    }

    @objc private func showWords() {
        learned = nil
        rebuildMenu()
        if wordsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: WordsView(vocabulary: .shared)))
            window.title = "Names & Words"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            wordsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        wordsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func pickModel(_ sender: NSMenuItem) {
        guard let model = sender.representedObject as? String, model != selectedModel else { return }
        selectedModel = model
        loadModel(model)
    }

    @objc private func restartApp() {
        let bundlePath = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.5; /usr/bin/open \"\(bundlePath)\""]
        try? task.run()
        NSApp.terminate(nil)
    }

    @objc private func toggleLive(_ sender: NSMenuItem) {
        typesLive.toggle()
        rebuildMenu()
    }

    @objc private func toggleTidy(_ sender: NSMenuItem) {
        tidiesText.toggle()
        rebuildMenu()
    }

    @objc private func toggleLogin(_ sender: NSMenuItem) {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            setStatus("Login item failed: \(error.localizedDescription)", symbol: "exclamationmark.triangle")
        }
        rebuildMenu()
    }
}
