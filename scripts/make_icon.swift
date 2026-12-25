// Renders the Whisperly app icon: black/graphite rounded square
// with the pill's uneven white bars. Run: swift scripts/make_icon.swift
import AppKit

let sizes = [16, 32, 64, 128, 256, 512, 1024]
let iconsetURL = URL(fileURLWithPath: "AppIcon.iconset")
try? FileManager.default.removeItem(at: iconsetURL)
try! FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

// The recording pill's own bars, caught mid-word. Tiny sizes get fewer,
// thicker bars with the same lopsided shape so they stay crisp.
let pillBars: [CGFloat] = [0.30, 0.63, 0.45, 0.54, 1.0, 0.73, 0.48, 0.85, 0.70, 0.29, 0.32]
let smallBars: [CGFloat] = [0.24, 0.45, 1.0, 0.75, 0.47, 0.72, 0.37]

func render(_ pixels: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .calibratedRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let s = CGFloat(pixels)
    // macOS icon grid: content square ~82% of canvas, centered.
    let inset = s * 0.09
    let square = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = square.width * 0.225
    let path = NSBezierPath(roundedRect: square, xRadius: radius, yRadius: radius)

    let gradient = NSGradient(colors: [
        NSColor(calibratedWhite: 0.22, alpha: 1),
        NSColor(calibratedWhite: 0.07, alpha: 1)
    ])!
    gradient.draw(in: path, angle: -90)

    // Waveform bars.
    let bars = pixels <= 32 ? smallBars : pillBars
    let waveWidth = square.width * (pixels <= 32 ? 0.60 : 0.61)
    let maxBarHeight = square.height * (pixels <= 32 ? 0.56 : 0.48)
    let step = waveWidth / (CGFloat(bars.count) - 0.5)
    let barWidth = step * 0.5
    let gap = step - barWidth
    var x = square.midX - waveWidth / 2

    for h in bars {
        let barH = max(barWidth, h * maxBarHeight)
        let y = square.midY - barH / 2
        let color = NSColor(calibratedWhite: 0.97, alpha: 1)
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: barWidth, height: barH),
                     xRadius: barWidth / 2, yRadius: barWidth / 2).fill()
        x += barWidth + gap
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

for size in sizes {
    let rep = render(size)
    let png = rep.representation(using: .png, properties: [:])!
    if size <= 512 {
        try! png.write(to: iconsetURL.appendingPathComponent("icon_\(size)x\(size).png"))
    }
    if size >= 32 {
        try! png.write(to: iconsetURL.appendingPathComponent("icon_\(size / 2)x\(size / 2)@2x.png"))
    }
}
print("iconset written")
