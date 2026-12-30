import Foundation

/// Edits ~/.config/textup in place. Shared by the CLI and the settings window, so both keep comments and order.
enum ConfigFile {
    static func text() -> String {
        (try? String(contentsOf: Config.file, encoding: .utf8)) ?? ""
    }

    static func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: Config.dir, withIntermediateDirectories: true)
        try text.write(to: Config.file, atomically: true, encoding: .utf8)
    }

    /// Sets (or with nil, removes) one key in the file.
    static func set(_ key: String, _ value: String?) throws {
        try write(setting(text(), key: key, value: value))
    }

    static func lineKey(_ line: String) -> String? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard !t.hasPrefix("#"), let eq = t.firstIndex(of: "=") else { return nil }
        return t[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// `# key = …` (a commented-out example), so a new value lands next to it.
    static func isCommented(_ line: String, key: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("#") else { return false }
        let body = t.drop { $0 == "#" || $0 == " " }
        guard body.lowercased().hasPrefix(key) else { return false }
        return body.dropFirst(key.count).trimmingCharacters(in: .whitespaces).hasPrefix("=")
    }

    /// Sets (or with nil, removes) a key in the config text, keeping comments and order.
    static func setting(_ text: String, key: String, value: String?) -> String {
        var lines = text.components(separatedBy: "\n")
        let found = lines.indices.filter { lineKey(lines[$0]) == key }
        guard let value else {
            for i in found.reversed() { lines.remove(at: i) }
            return lines.joined(separator: "\n")
        }
        let newLine = "\(key) = \(value)"
        if let last = found.last {
            lines[last] = newLine
            for i in found.dropLast().reversed() { lines.remove(at: i) }
        } else if let c = lines.lastIndex(where: { isCommented($0, key: key) }) {
            lines.insert(newLine, at: c + 1)
        } else if lines.last == "" {
            lines.insert(newLine, at: lines.count - 1)
        } else {
            lines.append(newLine)
        }
        return lines.joined(separator: "\n")
    }

    static func explicitKeys() -> Set<String> {
        Set(text().components(separatedBy: "\n").compactMap(lineKey))
    }

    // MARK: modes

    static let modeNameRule = "模式名稱只能用文字、數字、-、_、."

    static func isValidModeName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && name.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0)
        }
    }

    /// Names of all mode files, enabled or not.
    static func modeFiles() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Config.modesDir.path)) ?? []
        return names.filter { $0.hasSuffix(".md") }.map { String($0.dropLast(3)) }.sorted()
    }

    static func setModes(_ names: [String]) throws {
        try set("modes", names.joined(separator: ", "))
    }

    static func writeMode(_ name: String, _ prompt: String) throws {
        try FileManager.default.createDirectory(at: Config.modesDir, withIntermediateDirectories: true)
        try (prompt.trimmingCharacters(in: .whitespacesAndNewlines) + "\n")
            .write(to: Config.modeFile(name), atomically: true, encoding: .utf8)
    }
}
