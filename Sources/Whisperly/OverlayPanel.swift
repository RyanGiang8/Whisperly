import AppKit
import QuartzCore

/// Live voice bars. Animated at 60 fps: bars peak in the middle, each one
/// flickers on its own rhythm while you speak, and a soft travelling wave
/// keeps them moving during pauses. Grey → white as the voice gets louder.
final class WaveformView: NSView {
    private let barCount = 11
    private let barWidth: CGFloat = 2

    private var heights: [CGFloat]          // what's drawn, 0…1
    private var inputLevel: CGFloat = 0     // latest mic level, 0…1
    private var displayLevel: CGFloat = 0   // smoothed mic level
    private var phase: Double = 0

    private static let dim = NSColor(calibratedWhite: 0.5, alpha: 1)
    private static let bright = NSColor(calibratedWhite: 1.0, alpha: 1)

    init() {
        heights = Array(repeating: 0, count: barCount)
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func push(_ level: CGFloat) {
        inputLevel = max(0, min(1, level))
    }

    func reset() {
        inputLevel = 0
        displayLevel = 0
        phase = 0
        heights = Array(repeating: 0, count: barCount)
        needsDisplay = true
    }

    /// Advance one frame (called at 60 fps by the panel).
    func tick(dt: Double) {
        phase += dt

        // Fast attack, slower release, so syllables "pop" and fall gracefully.
        let k: CGFloat = inputLevel > displayLevel ? 0.55 : 0.10
        displayLevel += (inputLevel - displayLevel) * k

        let center = CGFloat(barCount - 1) / 2
        for i in 0..<barCount {
            let d = abs(CGFloat(i) - center) / center           // 0 middle … 1 edge
            let envelope = 1 - 0.6 * d * d                       // taller in the middle
            let speed = 6.0 + Double(i % 4) * 1.7                // each bar its own rhythm
            let wobble = CGFloat(0.5 + 0.5 * sin(phase * speed + Double(i) * 1.9))
            let voiced = displayLevel * envelope * (0.45 + 0.55 * wobble)
            // Gentle wave rolling across the bars when it's quiet.
            let idle = 0.12 + 0.26 * CGFloat(0.5 + 0.5 * sin(phase * 4.0 - Double(i) * 0.65))
            let target = max(idle * envelope, voiced)

            let ease: CGFloat = target > heights[i] ? 0.45 : 0.16
            heights[i] += (target - heights[i]) * ease
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let gap = (bounds.width - CGFloat(barCount) * barWidth) / CGFloat(barCount - 1)
        for (i, level) in heights.enumerated() {
            let h = max(2, level * bounds.height)
            let x = CGFloat(i) * (barWidth + gap)
            let y = (bounds.height - h) / 2
            let color = Self.dim.blended(withFraction: min(1, level * 1.3), of: Self.bright) ?? Self.dim
            color.setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: y, width: barWidth, height: h),
                         xRadius: barWidth / 2, yRadius: barWidth / 2).fill()
        }
    }
}

/// One line of live text. Confirmed words are white, words still being worked
/// out are grey. When it runs out of room the newest words stay in view and
/// older ones slide out under a soft fade on the left.
final class LiveTextView: NSView {
    private var line = NSAttributedString()
    private(set) var textWidth: CGFloat = 0
    private var scroll: CGFloat = 0
    private var firstWord = 0

    func set(confirmed: [String], latest: [String]) {
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        // Only the tail can ever be visible.
        let start = max(0, latest.count - 24)
        let text = NSMutableAttributedString()
        for i in start..<max(start, latest.count) {
            let color = NSColor(calibratedWhite: i < confirmed.count ? 0.97 : 0.55, alpha: 1)
            text.append(NSAttributedString(string: (i > start ? " " : "") + latest[i],
                                           attributes: [.font: font, .foregroundColor: color]))
        }
        // Dropping words off the front must not make the line jump.
        if start > firstWord {
            let dropped = latest[firstWord..<start].joined(separator: " ") + " "
            scroll = max(0, scroll - (dropped as NSString).size(withAttributes: [.font: font]).width)
        }
        firstWord = start
        line = text
        textWidth = ceil(text.size().width)
        needsDisplay = true
    }

    func reset() {
        line = NSAttributedString()
        textWidth = 0
        scroll = 0
        firstWord = 0
        needsDisplay = true
    }

    func tick(dt: Double) {
        let target = max(0, textWidth - bounds.width)
        guard abs(target - scroll) > 0.1 else { return }
        scroll += (target - scroll) * CGFloat(1 - exp(-dt * 12))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard line.length > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        line.draw(at: NSPoint(x: -scroll, y: (bounds.height - line.size().height) / 2))
        if scroll > 0.5 {
            ctx.setBlendMode(.destinationIn)
            let fade = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(),
                                  colors: [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 1)] as CFArray,
                                  locations: [0, 1])!
            ctx.drawLinearGradient(fade, start: .zero, end: CGPoint(x: min(24, scroll), y: 0),
                                   options: [.drawsAfterEndLocation])
        }
        ctx.endTransparencyLayer()
    }
}

/// Small black capsule just above the Dock, shown only while Fn is held.
/// Opens outward from the centre (left and right, with a slight spring)
/// and closes back into the centre on release. Once words arrive it widens
/// to show them beside the voice bars.
final class OverlayPanel {
    private var panel: NSPanel?
    private let pill = NSView()
    private let waveform = WaveformView()
    private let textView = LiveTextView()

    private let pillSize = NSSize(width: 64, height: 24)
    private let waveSize = NSSize(width: 38, height: 14)
    private let overshootRoom: CGFloat = 16         // window slack for the spring
    private let maxTextWidth: CGFloat = 230
    private let textGap: CGFloat = 9

    /// Extra width currently given to the live text, eased toward its target.
    private var textRoom: CGFloat = 0

    // Open/close animation state. progress: 0 = closed dot, 1 = full pill.
    private var progress: CGFloat = 0
    private var animFrom: CGFloat = 0
    private var animTo: CGFloat = 0
    private var animStart: CFTimeInterval = 0
    private var animDuration: Double = 0
    private var opening = false
    private var timer: Timer?
    private var lastTick: CFTimeInterval = 0

    /// Hidden slow-motion knob for testing: `defaults write com.ryangiang.whisperly pillAnimationScale 10`
    private var slowdown: Double {
        let v = UserDefaults.standard.double(forKey: "pillAnimationScale")
        return v > 0 ? v : 1
    }

    func showRecording() {
        if panel == nil { build() }
        guard let panel else { return }
        waveform.reset()
        if !panel.isVisible {
            progress = 0
            textRoom = 0
            textView.reset()
            panel.setFrame(windowFrame(), display: false)
            apply()
            panel.orderFrontRegardless()
        }
        startAnimation(to: 1, duration: 0.34, opening: true)
    }

    func pushLevel(_ level: CGFloat) {
        waveform.push(level)
    }

    func setText(confirmed: [String], latest: [String]) {
        textView.set(confirmed: confirmed, latest: latest)
    }

    func hide() {
        guard let panel, panel.isVisible else { return }
        startAnimation(to: 0, duration: 0.24, opening: false)
    }

    // MARK: - Animation

    private func startAnimation(to target: CGFloat, duration: Double, opening: Bool) {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            progress = target
            apply()
            if target == 0 { finishClose() } else { startTimer() }
            return
        }
        animFrom = progress
        animTo = target
        animStart = CACurrentMediaTime()
        animDuration = duration * slowdown
        self.opening = opening
        startTimer()
    }

    private func startTimer() {
        guard timer == nil else { return }
        lastTick = CACurrentMediaTime()
        let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let dt = (now - lastTick) / slowdown
        waveform.tick(dt: dt)
        textView.tick(dt: dt)
        lastTick = now

        // Widen for new words; never shrink mid-sentence if a guess gets shorter.
        let wanted = textView.textWidth > 0 ? min(maxTextWidth, textView.textWidth) + textGap : 0
        if wanted - textRoom > 0.25 {
            textRoom += (wanted - textRoom) * CGFloat(1 - exp(-dt * 11))
            apply()
        }

        if animFrom != animTo {
            let t = min(1, (now - animStart) / max(animDuration, 0.001))
            let eased = opening ? Self.easeOutBack(t) : Self.easeInOutCubic(t)
            progress = animFrom + (animTo - animFrom) * CGFloat(eased)
            apply()
            if t >= 1 {
                progress = animTo
                animFrom = animTo
                apply()
                if animTo == 0 { finishClose() }
            }
        }
    }

    private func finishClose() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
    }

    /// Lays out the pill for the current progress.
    private func apply() {
        guard let panel else { return }
        let bounds = panel.contentView?.bounds ?? .zero
        let full = pillSize.width + textRoom
        let width = pillSize.height + (full - pillSize.height) * progress
        pill.frame = NSRect(x: (bounds.width - width) / 2, y: 0,
                            width: width, height: pillSize.height)
        // Bars and text are laid out as one group centred in the capsule.
        let left = (width - waveSize.width - textRoom) / 2
        waveform.frame = NSRect(x: left,
                                y: (pillSize.height - waveSize.height) / 2,
                                width: waveSize.width, height: waveSize.height)
        pill.alphaValue = min(1, max(0, progress * 2.5))
        waveform.alphaValue = min(1, max(0, (progress - 0.35) / 0.5))
        textView.frame = NSRect(x: left + waveSize.width + textGap, y: 0,
                                width: max(0, textRoom - textGap), height: pillSize.height)
        textView.alphaValue = waveform.alphaValue
        panel.invalidateShadow()
    }

    private static func easeOutBack(_ t: Double) -> Double {
        let c1 = 1.3, c3 = c1 + 1
        let u = t - 1
        return 1 + c3 * u * u * u + c1 * u * u
    }

    private static func easeInOutCubic(_ t: Double) -> Double {
        t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }

    // MARK: - Setup

    private func build() {
        let panel = NSPanel(contentRect: windowFrame(),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered,
                            defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let content = NSView(frame: NSRect(origin: .zero, size: windowFrame().size))
        content.wantsLayer = true

        pill.wantsLayer = true
        pill.layer?.backgroundColor = NSColor(calibratedWhite: 0.06, alpha: 0.94).cgColor
        pill.layer?.cornerRadius = pillSize.height / 2
        pill.layer?.borderWidth = 1
        pill.layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.16).cgColor
        pill.layer?.masksToBounds = true    // capsule edges reveal the bars as it opens

        pill.addSubview(waveform)
        textView.clipsToBounds = true       // scrolled-out words must not cover the bars
        pill.addSubview(textView)
        content.addSubview(pill)
        panel.contentView = content

        self.panel = panel
    }

    /// Window: widest pill plus spring slack, bottom-centre above the Dock.
    private func windowFrame() -> NSRect {
        let screen = NSScreen.main?.visibleFrame ?? .zero
        let width = pillSize.width + textGap + maxTextWidth + overshootRoom * 2
        return NSRect(x: screen.midX - width / 2,
                      y: screen.minY + 14,
                      width: width,
                      height: pillSize.height)
    }
}
