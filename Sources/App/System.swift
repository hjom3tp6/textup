import AppKit
import ApplicationServices

enum SystemIO {
    static var trusted: Bool { AXIsProcessTrusted() }

    static func promptAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// Selected text of the focused element via Accessibility (instant, no clipboard).
    /// nil or "" can mean either "nothing selected" or "app doesn't expose it".
    static func axSelection() -> String? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let el = focused, CFGetTypeID(el) == AXUIElementGetTypeID() else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el as! AXUIElement, kAXSelectedTextAttribute as CFString, &value) == .success
        else { return nil }
        return value as? String
    }

    /// Falls back to ⌘C for apps without AX text support (Chrome, Electron, terminals…),
    /// then restores the clipboard. Calls back on main with the text or nil.
    /// A copy that lands after the timeout still gets the clipboard restored (`late` reports it).
    static func copySelection(timeout: TimeInterval = 0.35, late: ((Int) -> Void)? = nil,
                              completion: @escaping (String?) -> Void) {
        let pb = NSPasteboard.general
        let saved = snapshot(pb)
        let before = pb.changeCount
        let start = Date()
        postKey(8, flags: .maskCommand) // c
        var answered = false
        func poll() {
            let elapsed = Date().timeIntervalSince(start)
            if pb.changeCount != before {
                let text = pb.string(forType: .string)
                restore(pb, saved)
                ClipboardWatcher.shared.ownWrite()
                if answered { late?(Int(elapsed * 1000)) } else { completion(text) }
                return
            }
            if !answered && elapsed > timeout {
                answered = true
                completion(nil)
            }
            if elapsed < 1.5 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.01, execute: poll) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01, execute: poll)
    }

    /// Selected text, fastest source first: AX → just copied on select by `source` → ⌘C.
    static func grabSelection(source: pid_t?, late: ((Int) -> Void)? = nil,
                              completion: @escaping (String?, String) -> Void) {
        if trusted, let s = axSelection(), !s.isEmpty {
            return completion(s, "ax")
        }
        if let s = ClipboardWatcher.shared.recent(from: source) {
            return completion(s, "copied-on-select")
        }
        guard trusted else { return completion(nil, "no-permission") }
        // Terminals, Chrome and Electron apps report "" even with a selection: try ⌘C.
        copySelection(late: late) { completion($0, "cmd-c") }
    }

    static func setClipboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        ClipboardWatcher.shared.ownWrite()
    }

    /// ⌘V into whatever app is frontmost.
    static func paste() {
        postKey(9, flags: .maskCommand) // v (key code, so IMEs don't intercept)
    }

    private static func postKey(_ code: CGKeyCode, flags: CGEventFlags) {
        // Private state: ignore modifiers the user is still holding from the hotkey.
        let src = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
            e?.flags = flags
            // Session tap: the HID tap would merge in modifiers still physically held
            // (e.g. option from option+space), turning ⌘C into ⌘⌥C.
            e?.post(tap: .cgSessionEventTap)
        }
    }

    private static func snapshot(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pb.pasteboardItems ?? []).map { item in
            var d: [NSPasteboard.PasteboardType: Data] = [:]
            for t in item.types { if let v = item.data(forType: t) { d[t] = v } }
            return d
        }
    }

    private static func restore(_ pb: NSPasteboard, _ items: [[NSPasteboard.PasteboardType: Data]]) {
        pb.clearContents()
        let objs = items.map { dict -> NSPasteboardItem in
            let it = NSPasteboardItem()
            for (t, v) in dict { it.setData(v, forType: t) }
            return it
        }
        if !objs.isEmpty { pb.writeObjects(objs) }
    }
}

/// Remembers when the clipboard last changed and which app was in front, so a selection that
/// was already copied on select (Claude Code's TUI via OSC 52, tmux, copy-on-select terminals)
/// can be used when the app itself reports no selection.
final class ClipboardWatcher {
    static let shared = ClipboardWatcher()
    private let pb = NSPasteboard.general
    private var lastCount = NSPasteboard.general.changeCount
    private var lastChange: (date: Date, pid: pid_t)?

    func start() {
        Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.check() }
    }

    private func check() {
        let c = pb.changeCount
        guard c != lastCount else { return }
        lastCount = c
        lastChange = NSWorkspace.shared.frontmostApplication.map { (Date(), $0.processIdentifier) }
    }

    /// Call after textup writes the clipboard itself, so it isn't mistaken for a selection.
    func ownWrite() {
        lastCount = pb.changeCount
        lastChange = nil
    }

    /// Clipboard text if `pid` put it there within `seconds`.
    func recent(from pid: pid_t?, within seconds: TimeInterval = 8) -> String? {
        check()
        guard let pid, let lc = lastChange, lc.pid == pid, Date().timeIntervalSince(lc.date) < seconds,
              let text = pb.string(forType: .string), !text.isEmpty else { return nil }
        return text
    }
}
