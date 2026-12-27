import AppKit
import CoreImage

/// One word of the preview. It fades in out of a blur, and can melt back.
private final class PreviewWord {
    static let bleed: CGFloat = 8           // room around the text for the blur
    static let font = NSFont.systemFont(ofSize: 12, weight: .medium)
    static let space = (" " as NSString).size(withAttributes: [.font: font]).width
    private static let blurContext = CIContext()

    private(set) var text: String
    private(set) var width: CGFloat = 0
    var x: CGFloat?                         // eases toward its place in the line
    var age: Double                         // seconds since it began to appear
    private(set) var rise: CGFloat = 0      // it comes up into place as it sharpens
    private(set) var layer: CALayer?
    private var sharp: CALayer?
    private var soft: CALayer?

    init(_ text: String, age: Double = 0) {
        self.text = text
        self.age = age
        measure()
    }

    private func measure() {
        width = (text as NSString).size(withAttributes: [.font: Self.font]).width
    }

    /// Same word, new comma or capital: swap it without replaying the fade.
    func respell(_ new: String, scale: CGFloat) {
        guard new != text else { return }
        text = new
        measure()
        if layer != nil { draw(scale: scale) }
    }

    func appear(in parent: CALayer, scale: CGFloat) {
        guard layer == nil else { return }
        let box = CALayer(), sharp = CALayer(), soft = CALayer()
        box.addSublayer(soft)
        box.addSublayer(sharp)
        parent.addSublayer(box)
        layer = box
        self.sharp = sharp
        self.soft = soft
        draw(scale: scale)
    }

    func discard() {
        layer?.removeFromSuperlayer()
        layer = nil
        sharp = nil
        soft = nil
    }

    /// `melt` runs 0…1 as the whole preview dissolves.
    func pose(melt: CGFloat) {
        // The glass widens first, then the word comes into focus.
        let t = max(0, age - 0.07) * 28
        let shown = CGFloat(1 - (1 + t) * exp(-t))
        rise = (1 - shown) * 1.85
        let focus = max(0, shown * 1.6 - 0.6) * (1 - min(1, melt * 1.8))
        sharp?.opacity = Float(focus)
        soft?.opacity = Float(min(1, shown * 1.4) * (1 - focus) * (1 - melt))
    }

    private func draw(scale: CGFloat) {
        let lift = NSShadow()               // a faint edge, for bright pages behind the glass
        lift.shadowColor = NSColor(white: 0, alpha: 0.4)
        lift.shadowBlurRadius = 2.5
        let line = NSAttributedString(string: text, attributes: [.font: Self.font, .foregroundColor: NSColor.white,
                                                                 .shadow: lift])
        let size = NSSize(width: ceil(width) + Self.bleed * 2, height: ceil(line.size().height) + Self.bleed * 2)
        guard let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.scaleBy(x: scale, y: scale)
        context.setShouldSmoothFonts(false)     // light on glass looks too heavy otherwise
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        line.draw(at: NSPoint(x: Self.bleed, y: Self.bleed))
        NSGraphicsContext.restoreGraphicsState()
        guard let crisp = context.makeImage() else { return }

        let source = CIImage(cgImage: crisp)
        let blurred = source.applyingGaussianBlur(sigma: 2 * scale)
        let frame = CGRect(origin: .zero, size: size)
        layer?.bounds = frame
        for (part, image) in [(sharp, crisp), (soft, Self.blurContext.createCGImage(blurred, from: source.extent))] {
            part?.contents = image
            part?.contentsScale = scale
            part?.frame = frame
        }
    }
}

/// The line of words inside the glass.
private final class PreviewLine: NSView {
    private let line = CALayer()
    private let edge = CAGradientLayer()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(line)
        edge.startPoint = CGPoint(x: 0, y: 0.5)
        edge.endPoint = CGPoint(x: 1, y: 0.5)
        edge.colors = [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 1)]
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    var words: CALayer { line }

    /// `scroll` hides that much of the start under a soft fade.
    func place(scroll: CGFloat, scale: CGFloat) {
        line.bounds = bounds
        line.position = CGPoint(x: bounds.midX, y: bounds.midY)
        line.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        if scroll > 0.5 {
            edge.frame = bounds
            let pad = GlassPreview.padding
            edge.locations = [NSNumber(value: Double((pad - 4) / max(1, bounds.width))),
                              NSNumber(value: Double((pad - 4 + min(26, scroll)) / max(1, bounds.width)))]
            layer?.mask = edge
        } else {
            layer?.mask = nil
        }
    }
}

/// The glass capsule above the pill: it appears with your first word, widens
/// a moment ahead of each new one, and dissolves when you let go of Fn.
/// See `LiquidGlass` for the glass itself; a blurred capsule stands in if a
/// version of macOS can't draw it.
final class GlassPreview {
    static let padding: CGFloat = 13
    private let height: CGFloat = 26
    private let maxWidth: CGFloat = 620
    private let slack: CGFloat = 14         // room for the glass's own edge and shadow

    private var panel: NSPanel?
    private var glass = NSView()
    private let shade = NSView()            // tints the stand-in glass
    private let text = PreviewLine()

    private var words: [PreviewWord] = []
    private var fading: [PreviewWord] = []  // guesses that turned out wrong
    private var waiting: [String] = []
    private var untilNext: Double = 0

    private var width: CGFloat = 0
    private var speed: CGFloat = 0
    private var scroll: CGFloat = 0
    private var shown: CGFloat = 0          // 0 hidden … 1 solid
    private var melt: CGFloat = 0
    private var closing = false

    private var scale: CGFloat { panel?.backingScaleFactor ?? 2 }

    /// Ready for a new dictation. Nothing shows until the first word.
    func begin(above pill: NSRect, on screen: NSRect) {
        clear()
        if panel == nil { build() }
        let room = min(maxWidth, screen.width - 60) + slack * 2
        panel?.setFrame(NSRect(x: pill.midX - room / 2, y: pill.maxY + 6 - slack,
                               width: room, height: height + slack * 2), display: false)
    }

    /// The newest reading of everything said so far.
    func show(_ latest: [String]) {
        guard !closing, panel != nil else { return }
        let was = panel?.isVisible ?? false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, word) in words.enumerated() where i < latest.count && word.text != latest[i] {
            if Self.key(word.text) == Self.key(latest[i]) {
                word.respell(latest[i], scale: scale)
            } else {
                let better = PreviewWord(latest[i], age: 0.12)
                better.x = word.x
                words[i] = better
                fade(word)
            }
        }
        // A shorter guess: let go of the extra words.
        if latest.count < words.count {
            words[latest.count...].forEach(fade)
            words.removeSubrange(latest.count...)
        }
        CATransaction.commit()
        waiting = Array(latest.dropFirst(words.count))
        if !was, !waiting.isEmpty {
            untilNext = 0
            panel?.alphaValue = 0
            panel?.orderFrontRegardless()
        }
    }

    func dismiss(instantly: Bool = false) {
        waiting = []
        closing = true
        if instantly { clear() }
    }

    /// Everything is off the screen and nothing is moving.
    var isIdle: Bool { !(panel?.isVisible ?? false) }

    private func clear() {
        panel?.orderOut(nil)
        (words + fading).forEach { $0.discard() }
        words = []
        fading = []
        waiting = []
        (width, speed, scroll, shown, melt, closing) = (0, 0, 0, 0, 0, false)
    }

    private func fade(_ word: PreviewWord) {
        guard word.layer != nil else { return }
        word.age = min(word.age, 0.33)
        fading.append(word)
    }

    private static func key(_ word: String) -> String {
        word.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    // MARK: - Animation

    func tick(dt: Double) {
        guard let panel, panel.isVisible else { return }
        let dt = min(dt, 0.05)

        // Words arrive a few at a time; let them in one after another.
        untilNext -= dt
        if !waiting.isEmpty, untilNext <= 0 {
            words.append(PreviewWord(waiting.removeFirst()))
            untilNext = min(0.17, max(0.05, 0.6 / Double(waiting.count + 1)))
        }

        if closing {
            melt = min(1, melt + CGFloat(dt / 0.3))
            if melt >= 1 { clear(); return }
        } else {
            shown = min(1, shown + CGFloat(dt / 0.2))
        }

        let full = words.reduce(0) { $0 + $1.width } + PreviewWord.space * CGFloat(max(0, words.count - 1))
        let room = panel.frame.width - slack * 2
        let target = min(room, max(36, ceil(full) + Self.padding * 2))
        if width == 0 { width = target }
        // Critically damped spring: quick, no bounce, always continuous.
        // Taken in small steps: on a busy Mac one long step overshoots, and the
        // next ones swing wider and wider.
        let pull: CGFloat = 17, steps = max(1, ceil(dt * 120)), step = CGFloat(dt / steps)
        for _ in 0..<Int(steps) {
            speed += (pull * pull * (target - width) - 2 * pull * speed) * step
            width += speed * step
        }
        width = min(room, max(24, width))
        scroll += (max(0, full + Self.padding * 2 - room) - scroll) * CGFloat(1 - exp(-dt * 12))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let shrink = 1 - 0.035 * melt
        let w = width * shrink
        glass.frame = NSRect(x: (panel.frame.width - w) / 2, y: slack, width: w, height: height)
        (glass as? LiquidGlass)?.fit(width: w, scale: scale, dt: dt)
        shade.frame = glass.frame
        text.frame = glass.frame
        text.place(scroll: scroll, scale: shrink)

        var x = Self.padding - scroll
        for word in words {
            word.age += dt
            let at = word.x.map { $0 + (x + scroll - $0) * CGFloat(1 - exp(-dt * 18)) } ?? x + scroll
            word.x = at
            if at - scroll + word.width < -20 {
                word.discard()              // long gone under the left edge
            } else {
                word.appear(in: text.words, scale: scale)
                put(word)
            }
            x += word.width + PreviewWord.space
        }
        for word in fading {
            word.age -= dt * 2.2
            put(word)
        }
        fading.removeAll { word in
            guard word.age <= 0.07 else { return false }
            word.discard()
            return true
        }
        CATransaction.commit()
        let solid = shown * shown * (3 - 2 * shown)
        panel.alphaValue = solid * (1 - melt * melt * (3 - 2 * melt))
    }

    private func put(_ word: PreviewWord) {
        guard let layer = word.layer, let x = word.x else { return }
        let left = x - scroll - PreviewWord.bleed
        word.pose(melt: melt)
        layer.position = CGPoint(x: left + layer.bounds.width / 2, y: height / 2 - word.rise)
    }

    // MARK: - Setup

    private func build() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: height + slack * 2),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.appearance = NSAppearance(named: .darkAqua)
        let content = NSView()
        content.wantsLayer = true
        let liquid = LiquidGlass(height: height)
        glass = liquid ?? Self.makeGlass(height: height)
        content.addSubview(glass)
        shade.isHidden = liquid != nil
        shade.wantsLayer = true
        shade.layer?.cornerRadius = height / 2
        shade.layer?.backgroundColor = NSColor(srgbRed: 0.21, green: 0.195, blue: 0.195, alpha: 0.6).cgColor
        shade.layer?.borderWidth = 0.5
        shade.layer?.borderColor = NSColor(white: 1, alpha: 0.24).cgColor
        content.addSubview(shade)
        content.addSubview(text)
        panel.contentView = content
        self.panel = panel
    }

    private static func makeGlass(height: CGFloat) -> NSView {
        let blur = NSVisualEffectView()
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        let radius = height / 2
        let mask = NSImage(size: NSSize(width: height + 1, height: height), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        mask.resizingMode = .stretch
        blur.maskImage = mask
        return blur
    }
}
