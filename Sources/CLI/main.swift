import Foundation

// textup CLI: controls the running TextUp.app over IPC.socketPath, and edits ~/.config/textup directly.

let usage = """
textup — 控制 TextUp.app、改設定

用法:
  textup run [-m MODE | -p PROMPT] [TEXT...]   翻譯／潤稿，結果串流到 stdout（沒給 TEXT 就讀 stdin）
  textup open [-m MODE] [TEXT...]              打開視窗（有 TEXT 就直接跑）
  textup toggle | hide                         開關視窗（toggle 同快捷鍵，會抓選取文字）

  textup status                                app、sidecar、權限、設定狀態
  textup start | stop | restart [--sidecar]    啟動／結束／重啟 app（--sidecar 只重啟 claude 行程）
  textup login-item [on|off]                   開機自動啟動
  textup logs [-f] [-n N]                      看 ~/Library/Logs/textup.log

  textup config [show]                         列出所有設定的實際值
  textup config get KEY
  textup config set KEY VALUE                  改設定檔（保留註解），app 在跑就立刻套用
  textup config unset KEY                      拿掉設定，回到預設值
  textup config edit | check | reload | path

  textup mode [ls]                             列出模式（* = 預設）
  textup mode show NAME
  textup mode add NAME [PROMPT...]             新增模式（沒給 PROMPT 就讀 stdin 或開 $EDITOR）
  textup mode edit NAME
  textup mode rm NAME                          從清單移除並把檔案丟到垃圾桶
  textup mode enable | disable NAME            加入／移出 modes 清單（不刪檔）
  textup mode default NAME                     設為預設模式

  textup version

選項:
  --json        status / config / mode ls / run / version 輸出 JSON
  --no-start    run / open / toggle 不自動啟動 app
"""

// MARK: output helpers

func die(_ msg: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("textup: \(msg)\n".utf8))
    exit(code)
}

func warn(_ msg: String) {
    FileHandle.standardError.write(Data("textup: \(msg)\n".utf8))
}

func emit(_ s: String) {
    fputs(s, stdout)
    fflush(stdout)
}

func printJSON(_ obj: Any) {
    let opts: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: opts) else { die("JSON 輸出失敗") }
    emit(String(decoding: data, as: UTF8.self) + "\n")
}

func tilde(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
}

// MARK: arguments

var args = Array(CommandLine.arguments.dropFirst())
func flag(_ names: String...) -> Bool {
    guard let i = args.firstIndex(where: { names.contains($0) }) else { return false }
    args.remove(at: i)
    return true
}
func option(_ names: String...) -> String? {
    guard let i = args.firstIndex(where: { names.contains($0) }) else { return nil }
    guard i + 1 < args.count else { die("\(args[i]) 後面要接值") }
    let v = args[i + 1]
    args.removeSubrange(i...i + 1)
    return v
}
func next() -> String? { args.isEmpty ? nil : args.removeFirst() }
func rest() -> [String] { defer { args = [] }; return args }
func noMoreArgs() { if let a = args.first { die("多餘的參數：\(a)") } }

let json = flag("--json")
let noStart = flag("--no-start")

// MARK: the app bundle

func executablePath() -> String {
    var size: UInt32 = 0
    _NSGetExecutablePath(nil, &size)
    var buf = [CChar](repeating: 0, count: Int(size))
    _NSGetExecutablePath(&buf, &size)
    return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
}

/// The TextUp.app this CLI lives in (Contents/Helpers/textup), else the installed one.
let appURL: URL? = {
    let p = executablePath()
    if let r = p.range(of: ".app/Contents/") {
        return URL(fileURLWithPath: String(p[..<r.lowerBound]) + ".app")
    }
    let fm = FileManager.default
    return ["\(fm.homeDirectoryForCurrentUser.path)/Applications/TextUp.app", "/Applications/TextUp.app"]
        .first { fm.fileExists(atPath: $0) }
        .map { URL(fileURLWithPath: $0) }
}()

var version: String {
    guard let appURL, let info = NSDictionary(contentsOf: appURL.appendingPathComponent("Contents/Info.plist")),
          let v = info["CFBundleShortVersionString"] as? String else { return "?" }
    return v
}

func installDefaults() {
    Config.installDefaults(from: appURL?.appendingPathComponent("Contents/Resources"))
}

// MARK: processes

/// Runs a program with the terminal attached (editors, tail) and returns its exit code.
@discardableResult
func spawn(_ argv: [String]) -> Int32 {
    var pid: pid_t = 0
    let cargs = argv.map { strdup($0) } + [nil]
    defer { cargs.forEach { free($0) } }
    guard posix_spawnp(&pid, argv[0], nil, nil, cargs, environ) == 0 else { die("無法執行 \(argv[0])") }
    var status: Int32 = 0
    while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    return (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
}

/// Opens a file in $VISUAL / $EDITOR and waits. Falls back to the default text editor (no wait).
/// Returns true if it waited for the editor to close.
@discardableResult
func edit(_ url: URL) -> Bool {
    let env = ProcessInfo.processInfo.environment
    if let editor = [env["VISUAL"], env["EDITOR"]].compactMap({ $0 }).first(where: { !$0.isEmpty }), isatty(0) != 0 {
        spawn(["/bin/sh", "-c", "\(editor) \"$1\"", "sh", url.path])
        return true
    }
    spawn(["/usr/bin/open", "-t", url.path])
    return false
}

// MARK: talking to the app

func connect(autostart: Bool, timeout: TimeInterval = 5) -> IPC.Connection {
    if let c = IPC.Connection(timeout: timeout) { return c }
    guard autostart, !noStart else { die("TextUp 沒在執行（用 textup start 啟動）", code: 3) }
    startApp()
    guard let c = IPC.Connection(timeout: timeout) else { die("連不上 TextUp") }
    return c
}

@discardableResult
func request(_ req: [String: Any], autostart: Bool = false, timeout: TimeInterval = 5) -> [String: Any] {
    let c = connect(autostart: autostart, timeout: timeout)
    guard c.send(req) else { die("送出請求失敗") }
    guard let r = c.receive() else { die("TextUp 沒有回應") }
    if r["type"] as? String == "error" { die(r["message"] as? String ?? "未知錯誤") }
    return r
}

var appRunning: Bool { IPC.Connection(timeout: 1) != nil }

func startApp() {
    guard let appURL else { die("找不到 TextUp.app（先 make install）") }
    spawn(["/usr/bin/open", "-g", appURL.path])
    for _ in 0..<100 {
        if appRunning { return }
        usleep(100_000)
    }
    die("TextUp 啟動逾時，看 textup logs")
}

func stopApp() {
    request(["cmd": "quit"])
    for _ in 0..<50 {
        if !appRunning { return }
        usleep(100_000)
    }
    die("TextUp 沒有結束")
}

/// Tells a running app to reload now (it would also reload on the next hotkey press).
func notifyReload() {
    guard let c = IPC.Connection(timeout: 3), c.send(["cmd": "reload"]), let r = c.receive() else { return }
    for w in r["warnings"] as? [String] ?? [] { warn("警告：\(w)") }
}

// MARK: config file editing

func configText() -> String {
    (try? String(contentsOf: Config.file, encoding: .utf8)) ?? ""
}

func writeConfig(_ text: String) {
    do {
        try FileManager.default.createDirectory(at: Config.dir, withIntermediateDirectories: true)
        try text.write(to: Config.file, atomically: true, encoding: .utf8)
    } catch {
        die("寫入 \(tilde(Config.file.path)) 失敗：\(error.localizedDescription)")
    }
}

func lineKey(_ line: String) -> String? {
    let t = line.trimmingCharacters(in: .whitespaces)
    guard !t.hasPrefix("#"), let eq = t.firstIndex(of: "=") else { return nil }
    return t[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
}

/// `# key = …` (a commented-out example), so a new value lands next to it.
func isCommented(_ line: String, key: String) -> Bool {
    let t = line.trimmingCharacters(in: .whitespaces)
    guard t.hasPrefix("#") else { return false }
    let body = t.drop { $0 == "#" || $0 == " " }
    guard body.lowercased().hasPrefix(key) else { return false }
    return body.dropFirst(key.count).trimmingCharacters(in: .whitespaces).hasPrefix("=")
}

/// Sets (or with nil, removes) a key in the config text, keeping comments and order.
func setting(_ text: String, key: String, value: String?) -> String {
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

func explicitKeys() -> Set<String> {
    Set(configText().components(separatedBy: "\n").compactMap(lineKey))
}

func checkKey(_ key: String) -> String {
    let k = key.lowercased()
    guard Config.keys.contains(where: { $0.key == k }) else {
        die("不認得的設定 \(key)；可用：\(Config.keys.map(\.key).joined(separator: ", "))")
    }
    return k
}

func setConfig(_ key: String, _ value: String?) {
    writeConfig(setting(configText(), key: key, value: value))
    notifyReload()
}

// MARK: modes

func validModeName(_ name: String) -> String {
    let ok = !name.isEmpty && !name.hasPrefix(".") && name.unicodeScalars.allSatisfy {
        CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0)
    }
    guard ok else { die("模式名稱只能用英數字、-、_、.：\(name)") }
    return name
}

func modeFiles() -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: Config.modesDir.path)) ?? []
    return names.filter { $0.hasSuffix(".md") }.map { String($0.dropLast(3)) }.sorted()
}

func requireModeFile(_ name: String) {
    guard FileManager.default.fileExists(atPath: Config.modeFile(name).path) else {
        die("找不到模式 \(name)（\(tilde(Config.modeFile(name).path))）；用 textup mode add \(name) 新增")
    }
}

func setModes(_ names: [String]) {
    guard !names.isEmpty else { die("至少要留一個模式") }
    setConfig("modes", names.joined(separator: ", "))
}

func readStdin() -> String {
    String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
}

// MARK: commands

func cmdRun() {
    let mode = option("-m", "--mode")
    let prompt = option("-p", "--prompt")
    var text = rest().joined(separator: " ")
    if text.isEmpty, isatty(0) == 0 { text = readStdin() }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { die("沒有文字：textup run TEXT 或用 stdin 餵") }
    var req: [String: Any] = ["cmd": "run", "text": text]
    if let mode { req["mode"] = mode }
    if let prompt { req["prompt"] = prompt }

    let c = connect(autostart: true, timeout: 120)
    guard c.send(req) else { die("送出請求失敗") }
    var result = ""
    while let m = c.receive() {
        switch m["type"] as? String {
        case "delta":
            var t = m["text"] as? String ?? ""
            if result.isEmpty { t = String(t.drop { $0.isWhitespace }) }
            guard !t.isEmpty else { continue }
            result += t
            if !json { emit(t) }
        case "done":
            if json {
                printJSON(["text": result.trimmingCharacters(in: .whitespacesAndNewlines),
                           "ms": m["ms"] ?? 0, "warm": m["warm"] ?? false])
            } else if !result.hasSuffix("\n") {
                emit("\n")
            }
            exit(0)
        case "error":
            if !json, !result.isEmpty { emit("\n") }
            die(m["message"] as? String ?? "未知錯誤")
        default:
            continue
        }
    }
    die("和 TextUp 的連線中斷")
}

func cmdOpen() {
    let mode = option("-m", "--mode")
    var text = rest().joined(separator: " ")
    if text.isEmpty, isatty(0) == 0 { text = readStdin() }
    var req: [String: Any] = ["cmd": "show"]
    if !text.isEmpty { req["text"] = text }
    if let mode { req["mode"] = mode }
    request(req, autostart: true)
}

func cmdStatus() {
    guard let c = IPC.Connection(timeout: 3), c.send(["cmd": "status"]), let s = c.receive(),
          s["type"] as? String == "ok" else {
        if json { printJSON(["running": false, "config": Config.file.path]) }
        else { emit("TextUp     沒在執行（textup start 啟動）\nConfig     \(tilde(Config.file.path))\n") }
        exit(3)
    }
    if json {
        var s = s
        s["type"] = nil
        s["running"] = true
        s["config"] = Config.file.path
        s["log"] = logPath
        s["socket"] = IPC.socketPath
        return printJSON(s)
    }
    let sc = s["sidecar"] as? [String: Any] ?? [:]
    let modes = (s["modes"] as? [String] ?? []).enumerated().map { $0 == 0 ? "\($1)*" : $1 }.joined(separator: ", ")
    var claude: String
    if sc["running"] as? Bool != true {
        claude = "sidecar 沒在執行"
    } else {
        let spare = ["ready": "暖好待命", "warming": "暖機中", "none": "沒有 spare"][sc["spare"] as? String ?? ""] ?? "?"
        claude = spare
        if let runs = sc["runs"] as? Int, runs > 0 { claude += " · 執行中 \(runs)" }
        if let path = sc["claude"] as? String { claude += " · \(tilde(path))" } else { claude += " · 找不到 claude CLI" }
    }
    var lines = [
        ("TextUp", "執行中（pid \(s["pid"] ?? "?")，v\(s["version"] ?? "?")）"),
        ("Hotkey", s["hotkey"] as? String ?? "?"),
        ("Model", "\(s["model"] ?? "?")（effort \(s["effort"] ?? "?")）"),
        ("Modes", modes),
        ("Claude", claude),
        ("Access", s["accessibility"] as? Bool == true ? "已授權" : "未授權（System Settings → Privacy & Security → Accessibility）"),
        ("Login", s["loginItem"] as? Bool == true ? "開機自動啟動" : "off"),
        ("Config", tilde(Config.file.path)),
        ("Log", tilde(logPath)),
    ]
    for w in s["warnings"] as? [String] ?? [] { lines.append(("Warning", w)) }
    let width = lines.map { $0.0.count }.max() ?? 0
    for (k, v) in lines { emit(k.padding(toLength: width + 3, withPad: " ", startingAt: 0) + v + "\n") }
}

let logPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/textup.log").path

func cmdLogs() {
    let follow = flag("-f", "--follow")
    let n = option("-n") ?? "50"
    noMoreArgs()
    exit(spawn(["/usr/bin/tail", "-n", n] + (follow ? ["-F"] : []) + [logPath]))
}

func cmdConfig() {
    installDefaults()
    switch next() ?? "show" {
    case "show", "ls", "list":
        noMoreArgs()
        let c = Config.load()
        if json {
            var o: [String: Any] = [:]
            for (k, _) in Config.keys { o[k] = c.value(k) ?? "" }
            return printJSON(o)
        }
        let set = explicitKeys()
        let width = Config.keys.map { $0.key.count }.max() ?? 0
        for (k, _) in Config.keys {
            let v = c.value(k) ?? ""
            var line = "\(k.padding(toLength: width, withPad: " ", startingAt: 0)) = \(v)"
            if !set.contains(k) { line += v.isEmpty ? "# 自動偵測" : "  # 預設" }
            emit(line + "\n")
        }
        for w in c.warnings { warn("警告：\(w)") }
    case "get":
        guard let key = next() else { die("用法：textup config get KEY") }
        noMoreArgs()
        let v = Config.load().value(checkKey(key)) ?? ""
        json ? printJSON([key: v]) : emit(v + "\n")
    case "set":
        guard let key = next().map(checkKey), !args.isEmpty else { die("用法：textup config set KEY VALUE") }
        let value = rest().joined(separator: " ").trimmingCharacters(in: .whitespaces)
        var probe = Config()
        probe.set(key, value)
        if let w = probe.warnings.first { die(w) }
        if key == "modes" {
            for m in probe.modeNames where !FileManager.default.fileExists(atPath: Config.modeFile(m).path) {
                warn("警告：找不到 modes/\(m).md")
            }
        }
        setConfig(key, value)
    case "unset":
        guard let key = next().map(checkKey) else { die("用法：textup config unset KEY") }
        noMoreArgs()
        setConfig(key, nil)
    case "edit":
        noMoreArgs()
        if edit(Config.file) {
            let warnings = Config.load().warnings
            for w in warnings { warn("警告：\(w)") }
            notifyReload()
        }
    case "check":
        noMoreArgs()
        let warnings = Config.load().warnings
        if warnings.isEmpty { return emit("OK  \(tilde(Config.file.path))\n") }
        for w in warnings { emit(w + "\n") }
        exit(1)
    case "reload":
        noMoreArgs()
        let r = request(["cmd": "reload"])
        let warnings = r["warnings"] as? [String] ?? []
        for w in warnings { warn("警告：\(w)") }
    case "path":
        noMoreArgs()
        emit(Config.file.path + "\n")
    case let sub:
        die("不認得的 config 指令 \(sub)\n\n\(usage)")
    }
}

func cmdMode() {
    installDefaults()
    let enabled = Config.load().modeNames
    switch next() ?? "ls" {
    case "ls", "list":
        noMoreArgs()
        let all = enabled + modeFiles().filter { !enabled.contains($0) }
        let fm = FileManager.default
        if json {
            return printJSON(all.map { n -> [String: Any] in
                ["name": n, "enabled": enabled.contains(n), "default": n == enabled.first,
                 "file": Config.modeFile(n).path, "exists": fm.fileExists(atPath: Config.modeFile(n).path)]
            })
        }
        let width = all.map(\.count).max() ?? 0
        for n in all {
            var note: [String] = []
            if !enabled.contains(n) { note.append("停用") }
            if !fm.fileExists(atPath: Config.modeFile(n).path) { note.append("缺檔案") }
            let firstLine = Config.readMode(n)?.components(separatedBy: "\n").first ?? ""
            let summary = note.isEmpty ? firstLine : "(\(note.joined(separator: "、")))"
            let mark = n == enabled.first ? "*" : " "
            emit("\(mark) \(n.padding(toLength: width, withPad: " ", startingAt: 0))  \(summary)\n")
        }
    case "show", "cat":
        guard let name = next() else { die("用法：textup mode show NAME") }
        noMoreArgs()
        requireModeFile(name)
        emit((try? String(contentsOf: Config.modeFile(name), encoding: .utf8)) ?? "")
    case "add", "new":
        guard let name = next().map(validModeName) else { die("用法：textup mode add NAME [PROMPT...]") }
        let url = Config.modeFile(name)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            die("模式 \(name) 已存在；用 textup mode edit \(name) 修改")
        }
        var prompt = rest().joined(separator: " ")
        if prompt.isEmpty, isatty(0) == 0 { prompt = readStdin() }
        try? FileManager.default.createDirectory(at: Config.modesDir, withIntermediateDirectories: true)
        if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try? "".write(to: url, atomically: true, encoding: .utf8)
            guard edit(url) else {
                die("已建立 \(tilde(url.path))，寫好內容後執行 textup mode enable \(name)")
            }
            guard Config.readMode(name) != nil else {
                try? FileManager.default.removeItem(at: url)
                die("內容是空的，沒有新增")
            }
        } else {
            do { try (prompt.trimmingCharacters(in: .whitespacesAndNewlines) + "\n").write(to: url, atomically: true, encoding: .utf8) }
            catch { die("寫入 \(tilde(url.path)) 失敗：\(error.localizedDescription)") }
        }
        if !enabled.contains(name) { setModes(enabled + [name]) }
        emit("已新增模式 \(name)（\(tilde(url.path))）\n")
    case "edit":
        guard let name = next() else { die("用法：textup mode edit NAME") }
        noMoreArgs()
        requireModeFile(name)
        if edit(Config.modeFile(name)) { notifyReload() }
    case "rm", "remove", "delete":
        guard let name = next() else { die("用法：textup mode rm NAME") }
        noMoreArgs()
        let url = Config.modeFile(name)
        let exists = FileManager.default.fileExists(atPath: url.path)
        guard exists || enabled.contains(name) else { die("找不到模式 \(name)") }
        if enabled.contains(name) { setModes(enabled.filter { $0 != name }) }
        if exists {
            do { try FileManager.default.trashItem(at: url, resultingItemURL: nil) }
            catch { die("移到垃圾桶失敗：\(error.localizedDescription)") }
        }
        emit("已移除模式 \(name)\(exists ? "（檔案在垃圾桶）" : "")\n")
    case "enable":
        guard let name = next() else { die("用法：textup mode enable NAME") }
        noMoreArgs()
        requireModeFile(name)
        if !enabled.contains(name) { setModes(enabled + [name]) }
    case "disable":
        guard let name = next() else { die("用法：textup mode disable NAME") }
        noMoreArgs()
        guard enabled.contains(name) else { die("模式 \(name) 不在清單裡") }
        setModes(enabled.filter { $0 != name })
    case "default":
        guard let name = next() else { die("用法：textup mode default NAME") }
        noMoreArgs()
        requireModeFile(name)
        setModes([name] + enabled.filter { $0 != name })
    case let sub:
        die("不認得的 mode 指令 \(sub)\n\n\(usage)")
    }
}

// MARK: main

switch next() {
case nil, "help", "-h", "--help":
    emit(usage + "\n")
case "run", "r":
    cmdRun()
case "open", "show":
    cmdOpen()
case "toggle":
    noMoreArgs()
    request(["cmd": "toggle"], autostart: true)
case "hide":
    noMoreArgs()
    if appRunning { request(["cmd": "hide"]) }
case "status", "st":
    noMoreArgs()
    cmdStatus()
case "start":
    noMoreArgs()
    if appRunning { emit("TextUp 已經在執行\n") } else { startApp() }
case "stop", "quit":
    noMoreArgs()
    if appRunning { stopApp() }
case "restart":
    let sidecar = flag("--sidecar")
    noMoreArgs()
    if sidecar {
        request(["cmd": "restart-sidecar"])
    } else {
        if appRunning { stopApp() }
        startApp()
    }
case "login-item":
    var req: [String: Any] = ["cmd": "login-item"]
    switch next() {
    case nil: break
    case "on", "true", "enable": req["enable"] = true
    case "off", "false", "disable": req["enable"] = false
    case let v?: die("用法：textup login-item [on|off]（不是 \(v)）")
    }
    noMoreArgs()
    let r = request(req, autostart: true)
    let on = r["enabled"] as? Bool == true
    json ? printJSON(["enabled": on]) : emit("Launch at Login：\(on ? "on" : "off")\n")
case "logs", "log":
    cmdLogs()
case "config":
    cmdConfig()
case "mode", "modes":
    cmdMode()
case "version", "-v", "--version":
    noMoreArgs()
    json ? printJSON(["version": version, "app": appURL?.path as Any? ?? NSNull()]) : emit("textup \(version)\n")
case let cmd?:
    die("不認得的指令 \(cmd)\n\n\(usage)")
}
