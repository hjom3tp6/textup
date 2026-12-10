import Foundation

struct Mode {
    let name: String
    let prompt: String
}

struct Config {
    var hotkey = "option+space"
    var model = "claude-haiku-5-5"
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

    static var dir: URL {
        let env = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        let base = env.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        return base.appendingPathComponent("fanyi")
    }
    static var file: URL { dir.appendingPathComponent("config") }
    static var modesDir: URL { dir.appendingPathComponent("modes") }

    /// Newest mtime of the config file and the modes folder, to reload only on change.
    static func stamp() -> Date {
        let fm = FileManager.default
        var paths = [file.path, modesDir.path]
        if let names = try? fm.contentsOfDirectory(atPath: modesDir.path) {
            paths += names.map { modesDir.appendingPathComponent($0).path }
        }
        return paths.compactMap { (try? fm.attributesOfItem(atPath: $0))?[.modificationDate] as? Date }.max() ?? .distantPast
    }

    /// Writes the bundled defaults on first launch. Never overwrites existing files.
    static func installDefaults() {
        let fm = FileManager.default
        guard let src = Bundle.main.resourceURL?.appendingPathComponent("defaults") else { return }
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
        var c = Config()
        if let text = try? String(contentsOf: file, encoding: .utf8) {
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
        }
        for name in c.modeNames {
            let url = modesDir.appendingPathComponent("\(name).md")
            if let p = try? String(contentsOf: url, encoding: .utf8), !p.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                c.modes.append(Mode(name: name, prompt: p.trimmingCharacters(in: .whitespacesAndNewlines)))
            } else {
                c.warnings.append("找不到 modes/\(name).md")
            }
        }
        if c.modes.isEmpty {
            c.modes = [Mode(name: "translate", prompt: "Translate Chinese into English, and anything else into Traditional Chinese (Taiwan).")]
        }
        return c
    }

    private mutating func set(_ key: String, _ v: String, line: Int) {
        func bool() -> Bool? {
            switch v.lowercased() {
            case "true", "yes", "on", "1": return true
            case "false", "no", "off", "0": return false
            default: warnings.append("config:\(line) \(key) 要是 true/false"); return nil
            }
        }
        switch key {
        case "hotkey": hotkey = v
        case "model": model = v
        case "effort": effort = v
        case "prewarm": prewarm = bool() ?? prewarm
        case "grab-selection": grabSelection = bool() ?? grabSelection
        case "on-accept": onAccept = v.lowercased() == "copy" ? "copy" : "paste"
        case "modes":
            let names = v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if !names.isEmpty { modeNames = names }
        case "font-size": fontSize = CGFloat(Double(v) ?? Double(fontSize))
        case "width": width = CGFloat(Double(v) ?? Double(width))
        case "claude": claude = v
        case "node": node = v
        default: warnings.append("config:\(line) 不認得的設定 \(key)")
        }
    }
}
