import Foundation

struct Mode {
    let name: String
    let prompt: String
}

struct Config {
    var hotkey = "option+space"
    var model = "claude-sonnet-5-6"
    var effort = "low"
    var prewarm = true
    var grabSelection = true
    var onAccept = "paste"
    var modeNames = ["translate", "correct"]
    var fontSize: CGFloat = 14
    var width: CGFloat = 680
    var claude = ""
    var node = ""

    var modes: [Mode] = []
    var warnings: [String] = []

    /// Every config key, in the order `textup config` shows them.
    static let keys: [(key: String, help: String)] = [
        ("hotkey", "全域快捷鍵，例如 option+space、ctrl+cmd+t"),
        ("model", "Claude 模型"),
        ("effort", "low / medium / high / xhigh / max"),
        ("prewarm", "常駐暖好的 claude 行程（true/false）"),
        ("grab-selection", "按快捷鍵時帶入選取文字（true/false）"),
        ("on-accept", "結果出來後按 Enter：paste / copy"),
        ("modes", "模式清單，逗號分隔，第一個是預設"),
        ("font-size", "字級"),
        ("width", "視窗寬度"),
        ("claude", "claude CLI 路徑（空白 = 自動偵測）"),
        ("node", "node 路徑（空白 = 自動偵測）"),
    ]
    static let efforts = ["low", "medium", "high", "xhigh", "max"]

    static var dir: URL {
        let env = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        let base = env.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        return base.appendingPathComponent("textup")
    }
    static var file: URL { dir.appendingPathComponent("config") }
    static var modesDir: URL { dir.appendingPathComponent("modes") }
    static func modeFile(_ name: String) -> URL { modesDir.appendingPathComponent("\(name).md") }

    /// Newest mtime of the config file and the modes folder, to reload only on change.
    static func stamp() -> Date {
        let fm = FileManager.default
        var paths = [file.path, modesDir.path]
        if let names = try? fm.contentsOfDirectory(atPath: modesDir.path) {
            paths += names.map { modesDir.appendingPathComponent($0).path }
        }
        return paths.compactMap { (try? fm.attributesOfItem(atPath: $0))?[.modificationDate] as? Date }.max() ?? .distantPast
    }

    /// Writes the bundled defaults (`<resources>/defaults`) on first run. Never overwrites existing files.
    static func installDefaults(from resources: URL?) {
        let fm = FileManager.default
        guard let src = resources?.appendingPathComponent("defaults") else { return }
        try? fm.createDirectory(at: modesDir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: file.path) {
            try? fm.copyItem(at: src.appendingPathComponent("config"), to: file)
        }
        let srcModes = src.appendingPathComponent("modes")
        let existing = (try? fm.contentsOfDirectory(atPath: modesDir.path)) ?? []
        if existing.isEmpty, let names = try? fm.contentsOfDirectory(atPath: srcModes.path) {
            for n in names {
                try? fm.copyItem(at: srcModes.appendingPathComponent(n), to: modesDir.appendingPathComponent(n))
            }
        }
    }

    static func load() -> Config {
        parse((try? String(contentsOf: file, encoding: .utf8)) ?? "")
    }

    static func parse(_ text: String) -> Config {
        var c = Config()
        for (i, raw) in text.components(separatedBy: .newlines).enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else {
                c.warnings.append("config:\(i + 1) 缺少 =")
                continue
            }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
            }
            c.set(key, value, line: i + 1)
        }
        for name in c.modeNames {
            if let p = readMode(name) {
                c.modes.append(Mode(name: name, prompt: p))
            } else {
                c.warnings.append("找不到 modes/\(name).md")
            }
        }
        if c.modes.isEmpty {
            c.modes = [Mode(name: "translate", prompt: "Translate Chinese into English, and anything else into Traditional Chinese (Taiwan).")]
        }
        return c
    }

    /// A mode's instructions, or nil when the file is missing or empty.
    static func readMode(_ name: String) -> String? {
        guard let p = try? String(contentsOf: modeFile(name), encoding: .utf8) else { return nil }
        let t = p.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Applies one `key = value`. Problems go to `warnings` (prefixed with the line when given).
    mutating func set(_ key: String, _ v: String, line: Int? = nil) {
        let at = line.map { "config:\($0) " } ?? ""
        func bool() -> Bool? {
            switch v.lowercased() {
            case "true", "yes", "on", "1": return true
            case "false", "no", "off", "0": return false
            default: warnings.append("\(at)\(key) 要是 true/false"); return nil
            }
        }
        func number() -> CGFloat? {
            if let d = Double(v), d > 0 { return CGFloat(d) }
            warnings.append("\(at)\(key) 要是正數")
            return nil
        }
        switch key {
        case "hotkey":
            if Hotkey.parse(v) == nil { warnings.append("\(at)看不懂的 hotkey：\(v)") } else { hotkey = v }
        case "model": model = v
        case "effort":
            if Config.efforts.contains(v.lowercased()) { effort = v.lowercased() }
            else { warnings.append("\(at)effort 要是 \(Config.efforts.joined(separator: " / "))") }
        case "prewarm": prewarm = bool() ?? prewarm
        case "grab-selection": grabSelection = bool() ?? grabSelection
        case "on-accept":
            if ["paste", "copy"].contains(v.lowercased()) { onAccept = v.lowercased() }
            else { warnings.append("\(at)on-accept 要是 paste / copy") }
        case "modes":
            let names = v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if names.isEmpty { warnings.append("\(at)modes 不能是空的") } else { modeNames = names }
        case "font-size": fontSize = number() ?? fontSize
        case "width": width = number() ?? width
        case "claude": claude = v
        case "node": node = v
        default: warnings.append("\(at)不認得的設定 \(key)")
        }
    }

    /// The effective value of a key, formatted the way the config file spells it.
    func value(_ key: String) -> String? {
        func num(_ n: CGFloat) -> String { n == n.rounded() ? String(Int(n)) : String(Double(n)) }
        switch key {
        case "hotkey": return hotkey
        case "model": return model
        case "effort": return effort
        case "prewarm": return String(prewarm)
        case "grab-selection": return String(grabSelection)
        case "on-accept": return onAccept
        case "modes": return modeNames.joined(separator: ", ")
        case "font-size": return num(fontSize)
        case "width": return num(width)
        case "claude": return claude
        case "node": return node
        default: return nil
        }
    }
}
