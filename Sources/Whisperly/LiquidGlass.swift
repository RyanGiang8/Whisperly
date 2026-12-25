import AppKit

/// A capsule of clear glass. What's behind it is lightly frosted in the middle
/// and bends around the rim, with a thin bright line where the light catches.
/// It senses how bright the background is and darkens itself over white pages,
/// so the words stay readable.
///
/// Built from the window server's own live backdrop, looked up by name. If a
/// macOS version doesn't have it, `init?` returns nil and the app falls back.
final class LiquidGlass: NSView {
    private struct Slab {                   // one drawing of the glass, pixel by pixel
        var bend: [UInt8], frost: [UInt8], light: [UInt8]
        let wide: Int, high: Int
    }

    private let tall: CGFloat
    private let backdrop: CALayer
    private let tint = CALayer()
    private let light = CALayer()
    private var slab: Slab?
    private var scale: CGFloat = 0
    private var fitted = 0
    private var brightness = 0.0
    private var depth = 0.42                // how strong the tint is right now

    private static let rim = 9.2            // how far in from the edge the bending reaches
    private static let pull = 9.2           // how far the background is drawn inward there

    init?(height: CGFloat) {
        guard let kind = NSClassFromString("CABackdropLayer") as? CALayer.Type,
              ["gaussianBlur", "displacementMap", "variableBlur", "colorSaturate"]
                .allSatisfy({ Self.filter($0, [:]) != nil }) else { return nil }
        tall = height
        backdrop = kind.init()
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        for (key, value) in [("windowServerAware", true), ("groupName", "whisperly-glass"), ("scale", 1.0)] as [(String, Any)]
        where backdrop.responds(to: Self.setter(key)) { backdrop.setValue(value, forKey: key) }
        backdrop.cornerRadius = height / 2
        backdrop.masksToBounds = true
        if backdrop.responds(to: Self.setter("tracksLuma")) {
            backdrop.delegate = self
            backdrop.setValue(true, forKey: "tracksLuma")
        }
        tint.cornerRadius = height / 2
        [backdrop, tint, light].forEach { layer?.addSublayer($0) }
        paint()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Call inside a transaction with actions off, on every frame it changes.
    func fit(width: CGFloat, scale: CGFloat, dt: Double) {
        if scale != self.scale {
            self.scale = scale
            slab = Self.draw(height: tall, scale: scale)
            light.contents = slab.flatMap { Self.image($0.light, $0.wide, $0.high) }
            light.contentsScale = scale
            // Only the middle stretches; the round ends keep their shape.
            light.contentsCenter = CGRect(x: 0.5, y: 0, width: 0.001, height: 1)
            fitted = 0
        }
        let frame = CGRect(x: 0, y: 0, width: width, height: tall)
        [backdrop, tint, light].forEach { $0.frame = frame }
        let pixels = Int((width * scale).rounded())
        if pixels != fitted, let slab, pixels >= slab.wide {
            fitted = pixels
            // The bend map is numbers, not colours: tag it like the screen so
            // nothing gets converted on the way.
            let space = window?.screen?.colorSpace?.cgColorSpace
            if let bend = Self.stretch(slab.bend, slab, to: pixels, space: space), let frost = Self.stretch(slab.frost, slab, to: pixels) {
                backdrop.filters = [
                    Self.filter("gaussianBlur", ["inputRadius": 0.74, "inputNormalizeEdges": true]),
                    Self.filter("displacementMap", ["inputMaskImage": bend, "inputAmount": Self.pull * 2,
                                                     "inputOffset": NSValue(point: NSPoint(x: 0.5, y: 0.5))]),
                    Self.filter("variableBlur", ["inputMaskImage": frost, "inputRadius": 5.5, "inputNormalizeEdges": true]),
                    Self.filter("colorSaturate", ["inputAmount": 1.2]),
                ].compactMap { $0 }
            }
        }
        let goal = 0.42 + 0.24 * min(1, max(0, (brightness - 0.6) / 0.3))
        if abs(goal - depth) > 0.002 {
            depth += (goal - depth) * (1 - exp(-dt * 10))
            paint()
        }
    }

    private func paint() {
        tint.backgroundColor = CGColor(srgbRed: 24 / 255, green: 27 / 255, blue: 40 / 255, alpha: depth)
    }

    /// The window server reports how bright the background is, 0…1.
    @objc(backdropLayer:didChangeLuma:)
    private func backdropLayer(_ layer: CALayer, didChangeLuma luma: Double) {
        if Thread.isMainThread { brightness = luma } else { DispatchQueue.main.async { self.brightness = luma } }
    }

    // MARK: - Drawing

    private static func setter(_ key: String) -> Selector {
        Selector(("set" + key.prefix(1).uppercased() + key.dropFirst() + ":"))
    }

    private static func filter(_ type: String, _ values: [String: Any]) -> NSObject? {
        let make = Selector(("filterWithType:"))
        guard let kind = NSClassFromString("CAFilter") as? NSObject.Type, kind.responds(to: make),
              let filter = kind.perform(make, with: type)?.takeUnretainedValue() as? NSObject else { return nil }
        values.forEach { filter.setValue($1, forKey: $0) }
        return filter
    }

    /// Traces light through a rounded rim: how far each point of the background
    /// is shifted, where it's frosted, and where the edge shines.
    private static func draw(height: CGFloat, scale: CGFloat) -> Slab {
        let high = Int((height * scale).rounded()), wide = high + 2
        let half = Double(high) / 2, k = Double(scale), radius = Double(height) / 2
        var bend = [UInt8](repeating: 0, count: wide * high * 4), frost = bend, light = bend
        func curve(_ x: Double) -> Double { pow(1 - pow(1 - x, 4), 0.25) }
        func shift(_ t: Double) -> Double {
            guard t < 1 else { return 0 }
            let x = max(0.004, t), d = 0.002
            let slope = (curve(min(1, x + d)) - curve(max(0, x - d))) / (2 * d)
            let into = atan(slope), through = asin(sin(into) / 1.5)
            return min(1, (curve(x) + 0.35) * tan(into - through))
        }
        func byte(_ v: Double) -> UInt8 { UInt8(max(0, min(255, v.rounded()))) }
        for row in 0..<high {
            for column in 0..<wide {
                let y = (Double(row) + 0.5 - half) / k                       // down is positive
                // Two straight columns in the middle, round ends either side.
                let raw = Double(column) + 0.5 - Double(wide) / 2
                let x = abs(raw) <= 1 ? 0 : (raw - (raw < 0 ? -1 : 1)) / k
                let away = hypot(x, y), inside = radius - away
                let nx = away > 0.001 ? x / away : 0, ny = away > 0.001 ? y / away : 0
                let t = max(0, min(1, inside / rim)), move = shift(t), i = (row * wide + column) * 4
                // Red and green say which way (half is neutral, green runs up);
                // blue says how much, so the flat middle is left untouched.
                bend[i] = byte(127.5 - nx * 127.5)
                bend[i + 1] = byte(127.5 + ny * 127.5)
                bend[i + 2] = byte(255 * move)
                bend[i + 3] = 255
                let soft = byte(255 * t * t * (3 - 2 * t))
                for c in 0..<4 { frost[i + c] = soft }

                // The rim: brightest on top, fainter underneath, a thin dark line within.
                let e = inside * 1.625, face = -0.2 * nx - 0.98 * ny
                let line = max(0, 1 - abs(e - 0.55) / 0.62)
                let lit = 0.16 + 0.84 * (face > 0 ? face * face : 0.55 * face * face)
                let glow = pow(1 - t, 3) * 0.2 * 0.72 * (face > 0 ? face : -0.35 * face)
                let edge = max(0, min(1, inside * k + 0.5))
                let white = min(1, line * lit * 0.72 + glow) * edge
                let dark = max(0, 1 - abs(e - 1.9) / 1.5) * 0.12 * (1 - 0.5 * max(0, face)) * edge
                for c in 0..<3 { light[i + c] = byte(255 * white) }
                light[i + 3] = byte(255 * (white + dark * (1 - white)))
            }
        }
        return Slab(bend: bend, frost: frost, light: light, wide: wide, high: high)
    }

    /// Repeats the middle column until the picture is `width` pixels wide.
    private static func stretch(_ pixels: [UInt8], _ slab: Slab, to width: Int, space: CGColorSpace? = nil) -> CGImage? {
        let cap = slab.wide / 2, from = slab.wide * 4, to = width * 4
        var out = [UInt8](repeating: 0, count: to * slab.high)
        out.withUnsafeMutableBytes { out in
            pixels.withUnsafeBytes { source in
                for row in 0..<slab.high {
                    let read = source.baseAddress! + row * from, write = out.baseAddress! + row * to
                    write.copyMemory(from: read, byteCount: cap * 4)
                    (write + to - cap * 4).copyMemory(from: read + from - cap * 4, byteCount: cap * 4)
                    let middle = read.loadUnaligned(fromByteOffset: cap * 4, as: UInt32.self)
                    for column in cap..<max(cap, width - cap) {
                        write.storeBytes(of: middle, toByteOffset: column * 4, as: UInt32.self)
                    }
                }
            }
        }
        return image(out, width, slab.high, space: space)
    }

    private static func image(_ pixels: [UInt8], _ width: Int, _ height: Int, space: CGColorSpace? = nil) -> CGImage? {
        guard let data = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: data, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

extension LiquidGlass: CALayerDelegate {}
