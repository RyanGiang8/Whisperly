import AppKit

/// Puts text into the frontmost app: sets the clipboard, synthesizes Cmd+V,
/// then restores whatever was on the clipboard before.
@MainActor
enum Paster {
    /// Hands over the text only when an app asks for it, so we know whether
    /// the paste really happened.
    private final class Offer: NSObject, NSPasteboardItemDataProvider {
        let text: String
        private(set) var taken = false
        init(_ text: String) { self.text = text }

        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                        provideDataForType type: NSPasteboard.PasteboardType) {
            if type == .string { taken = true }
            item.setString(type == .string ? text : "", forType: type)
        }
    }

    /// Clipboard managers leave anything marked like this alone.
    private static let passing = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    /// Puts text on the clipboard and leaves it there (no Cmd+V, no restore).
    static func copyOnly(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Returns false if no app took the text. It stays on the clipboard then.
    static func paste(_ text: String, restoreAfter delay: Double = 0.6, patience: Double = 2) async -> Bool {
        let pasteboard = NSPasteboard.general

        // Snapshot current clipboard so we can restore it.
        let savedItems: [NSPasteboardItem] = pasteboard.pasteboardItems?.map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        } ?? []

        let offer = Offer(text), item = NSPasteboardItem()
        item.setDataProvider(offer, forTypes: [.string, passing])
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        let ours = pasteboard.changeCount

        sendCmdV()

        // A busy app can take a while to get to it.
        for _ in 0..<Int(patience * 50) where !offer.taken { try? await Task.sleep(for: .milliseconds(20)) }
        guard offer.taken else { return false }

        // Restore original clipboard after the paste lands.
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            // You copied something in the meantime: keep that instead.
            guard pasteboard.changeCount == ours else { return }
            pasteboard.clearContents()
            if !savedItems.isEmpty {
                pasteboard.writeObjects(savedItems)
            }
        }
        return true
    }

    /// Command, Control, Option or Shift is down.
    static var isKeyHeld: Bool {
        !CGEventSource.flagsState(.hidSystemState)
            .isDisjoint(with: [.maskCommand, .maskControl, .maskAlternate, .maskShift])
    }

    /// Waits for you to let go of Command and the like. A paste sent while
    /// you're switching apps goes to the app switcher and is lost.
    static func handsOff() async -> Bool {
        guard isKeyHeld else { return true }
        var free = 0
        for _ in 0..<500 {
            try? await Task.sleep(for: .milliseconds(20))
            free = isKeyHeld ? 0 : free + 1
            if free >= 10 { return true }   // long enough for the next app to come forward
        }
        return false
    }

    private static func sendCmdV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let vKey: CGKeyCode = 9

        let down = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true)
        down?.flags = .maskCommand
        let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false)
        up?.flags = .maskCommand

        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}
