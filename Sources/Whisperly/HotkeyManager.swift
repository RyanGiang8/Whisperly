import AppKit

/// Watches the Fn (Globe) key globally. Hold = start, release = stop.
/// Requires Accessibility permission (also needed for pasting).
final class HotkeyManager {
    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var fnDown = false
    private var watchdog: Timer?

    private static let fnKeyCode: UInt16 = 63

    func start() {
        let handler: (NSEvent) -> Void = { [weak self] event in
            self?.handle(event)
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: handler)
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            handler(event)
            return event
        }
    }

    private func handle(_ event: NSEvent) {
        guard event.keyCode == Self.fnKeyCode else { return }
        let isDown = event.modifierFlags.contains(.function)
        if isDown && !fnDown {
            fnDown = true
            onPress?()
            startWatchdog()
        } else if !isDown {
            release()
        }
    }

    private func release() {
        guard fnDown else { return }
        fnDown = false
        watchdog?.invalidate()
        watchdog = nil
        onRelease?()
    }

    /// macOS can swallow the key-up event (in password fields, for example),
    /// which would leave the mic on. So while Fn is held, also check the key
    /// itself. Only trusted once it has actually reported Fn as down.
    private func startWatchdog() {
        var seenDown = false
        var misses = 0
        watchdog?.invalidate()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            if CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn) {
                seenDown = true
                misses = 0
            } else if seenDown {
                misses += 1
                if misses >= 3 { self?.release() }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        watchdog = t
    }

    func stop() {
        if let m = globalMonitor { NSEvent.removeMonitor(m) }
        if let m = localMonitor { NSEvent.removeMonitor(m) }
        globalMonitor = nil
        localMonitor = nil
    }

    static func ensureAccessibilityPermission() -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }
}
