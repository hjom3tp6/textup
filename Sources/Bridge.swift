import Foundation

/// Runs the Node sidecar (Claude Agent SDK) and talks JSON lines over stdin/stdout.
final class Bridge {
    enum Event {
        case delta(Int, String)
        case done(Int, Int, Bool)
        case error(Int, String)
    }

    var onEvent: ((Event) -> Void)?

    private var proc: Process?
    private var stdin: FileHandle?
    private var buffer = Data()
    private var config: Config
    private var restarts = 0
    private var stopping = false
    private let log: FileHandle?

    static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/fanyi.log")

    init(config: Config) {
        self.config = config
        FileManager.default.createFile(atPath: Bridge.logURL.path, contents: nil)
        log = try? FileHandle(forWritingTo: Bridge.logURL)
        log?.truncateFile(atOffset: 0)
    }

    func start() {
        stopping = false
        guard let node = findNode() else {
            fail("找不到 node，請在 config 設定 node = /path/to/node")
            return
        }
        guard let script = Bundle.main.resourceURL?.appendingPathComponent("sidecar/index.mjs"),
              FileManager.default.fileExists(atPath: script.path) else {
            fail("app 裡缺少 sidecar，請重新 make install")
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: node)
        p.arguments = [script.path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\((node as NSString).deletingLastPathComponent):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = log ?? FileHandle.nullDevice
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            DispatchQueue.main.async { self?.consume(data) }
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.exited() }
        }
        do {
            try p.run()
        } catch {
            fail("啟動 sidecar 失敗：\(error.localizedDescription)")
            return
        }
        proc = p
        stdin = inPipe.fileHandleForWriting
        sendConfig()
    }

    func stop() {
        stopping = true
        try? stdin?.close()
        proc?.terminate()
        proc = nil
    }

    func restart() {
        stop()
        restarts = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.start() }
    }

    func update(config: Config) {
        let nodeChanged = config.node != self.config.node
        self.config = config
        if nodeChanged { restart() } else { sendConfig() }
    }

    func run(id: Int, system: String, text: String) {
        if proc == nil { start() }
        write(["type": "run", "id": id, "system": system, "text": text])
    }

    func cancel(id: Int) { write(["type": "cancel", "id": id]) }

    /// Make sure a spare is parked (e.g. after wake from sleep).
    func warm() { write(["type": "warm"]) }

    private func sendConfig() {
        write(["type": "config", "model": config.model, "effort": config.effort,
               "prewarm": config.prewarm, "claude": config.claude])
    }

    private func write(_ obj: [String: Any]) {
        guard let stdin, var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0A)
        try? stdin.write(contentsOf: data)
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = obj["type"] as? String, let id = obj["id"] as? Int else { continue }
            switch type {
            case "delta": onEvent?(.delta(id, obj["text"] as? String ?? ""))
            case "done": onEvent?(.done(id, obj["ms"] as? Int ?? 0, obj["warm"] as? Bool ?? false))
            case "error": onEvent?(.error(id, obj["message"] as? String ?? "unknown error"))
            default: break
            }
        }
    }

    private func exited() {
        proc = nil
        stdin = nil
        guard !stopping else { return }
        onEvent?(.error(-1, "sidecar 結束了，詳見 ~/Library/Logs/fanyi.log"))
        restarts += 1
        if restarts <= 5 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(restarts)) { self.start() }
        }
    }

    func note(_ msg: String) {
        log?.write(Data("[app] \(msg)\n".utf8))
    }

    private func fail(_ msg: String) {
        log?.write(Data("[app] \(msg)\n".utf8))
        onEvent?(.error(-1, msg))
    }

    private func findNode() -> String? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        if !config.node.isEmpty {
            return config.node.hasPrefix("~/") ? home + config.node.dropFirst(1) : config.node
        }
        let candidates = [
            "/opt/homebrew/bin/node",
            "/usr/local/bin/node",
            "\(home)/.local/share/fnm/aliases/default/bin/node",
            "\(home)/.volta/bin/node",
        ]
        if let c = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) { return c }
        // Last resort: ask a login shell (slow, once).
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "command -v node"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        let path = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").last ?? ""
        return path.hasPrefix("/") ? path : nil
    }
}
