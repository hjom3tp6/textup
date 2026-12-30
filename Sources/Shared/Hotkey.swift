import Carbon.HIToolbox
import Foundation

/// Global hotkey via Carbon RegisterEventHotKey (no Accessibility permission needed).
final class Hotkey {
    static let shared = Hotkey()
    var onPress: (() -> Void)?

    private var ref: EventHotKeyRef?
    private var handlerInstalled = false

    /// Returns an error message, or nil on success.
    func register(_ spec: String) -> String? {
        unregister()
        guard let (key, mods) = Hotkey.parse(spec) else { return "看不懂的 hotkey：\(spec)" }
        installHandler()
        let id = EventHotKeyID(signature: OSType(0x4659_4E59), id: 1) // 'FYNY'
        let status = RegisterEventHotKey(key, mods, id, GetApplicationEventTarget(), 0, &ref)
        return status == noErr ? nil : "hotkey \(spec) 註冊失敗（可能被其他 app 佔用）"
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
    }

    private func installHandler() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { Hotkey.shared.onPress?() }
            return noErr
        }, 1, &type, nil, nil)
    }

    static func parse(_ spec: String) -> (UInt32, UInt32)? {
        var mods: UInt32 = 0
        var key: UInt32?
        for part in spec.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch part {
            case "cmd", "command", "super": mods |= UInt32(cmdKey)
            case "ctrl", "control": mods |= UInt32(controlKey)
            case "opt", "option", "alt": mods |= UInt32(optionKey)
            case "shift": mods |= UInt32(shiftKey)
            default:
                guard let k = keyCodes[part] else { return nil }
                key = k
            }
        }
        guard let key else { return nil }
        return (key, mods)
    }

    /// Config spelling for a key press ("ctrl+shift+space"), or nil when it can't be a hotkey:
    /// an unknown key, or no modifier on anything but an F-key.
    static func spec(keyCode: UInt32, cmd: Bool, ctrl: Bool, option: Bool, shift: Bool) -> String? {
        // Several names share a code (return/enter, escape/esc): the longest is the most readable.
        guard let key = keyCodes.filter({ $0.value == keyCode }).keys.max(by: { ($0.count, $0) < ($1.count, $1) })
        else { return nil }
        let mods = [(ctrl, "ctrl"), (option, "option"), (shift, "shift"), (cmd, "cmd")].filter(\.0).map(\.1)
        guard !mods.isEmpty || isFunctionKey(key) else { return nil }
        return (mods + [key]).joined(separator: "+")
    }

    /// Only Shift plus a typing key: it also fires while typing with Shift held.
    static func firesWhileTyping(_ spec: String) -> Bool {
        let parts = spec.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let key = parts.last, !isFunctionKey(key) else { return false }
        return parts.dropLast().allSatisfy { $0 == "shift" }
    }

    /// "ctrl+shift+space" → "⌃⇧Space"
    static func display(_ spec: String) -> String {
        let symbols = ["cmd": "⌘", "command": "⌘", "super": "⌘", "ctrl": "⌃", "control": "⌃",
                       "opt": "⌥", "option": "⌥", "alt": "⌥", "shift": "⇧"]
        return spec.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
            .map { symbols[$0] ?? $0.capitalized }.joined()
    }

    private static func isFunctionKey(_ key: String) -> Bool {
        key.count > 1 && key.hasPrefix("f") && Int(key.dropFirst()) != nil
    }

    private static let keyCodes: [String: UInt32] = {
        var m: [String: UInt32] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
            "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
            "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
            "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
            "`": 50, "space": 49, "return": 36, "enter": 36, "tab": 48, "escape": 53, "esc": 53,
        ]
        let fkeys: [UInt32] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (i, c) in fkeys.enumerated() { m["f\(i + 1)"] = c }
        return m
    }()
}
