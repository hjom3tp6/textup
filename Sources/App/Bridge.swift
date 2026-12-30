import Foundation

/// Claude Code's login, as reported by `claude auth status` and the last run.
struct ClaudeAuth {
    let loggedIn: Bool
    let method: String?
    let plan: String?

    var isSubscription: Bool { method == "claude.ai" }
}

/// Runs the Node sidecar (Claude Agent SDK) and talks JSON lines over stdin/stdout.
final class Bridge {
    enum Event {
        case delta(Int, String)
        case done(Int, Int, Bool)
        /// auth: Claude refused the login, so logging in again would fix it.
        case error(Int, String, auth: Bool)
    }

    /// Sidecar status, as reported by the sidecar (nil when it isn't running).
    struct Status {
        let spare: String   // ready | warming | none
        let runs: Int
        let claude: String?
    }

    /// Events for runs started without a handler (the panel).
    var onEvent: ((Event) -> Void)?

    private var handlers: [Int: (Event) -> Void] = [:]
    private var statusWaiters: [(Status?) -> Void] = []
    private var authWaiters: [(ClaudeAuth?) -> Void] = []
    private var loginWaiter: ((Bool, String) -> Void)?
    private var nextExternalId = 1_000_000

    private var proc: Process?
    private var stdin: FileHandle?
    private var buffer = Data()
    private var config: Config
    private var restarts = 0
    private var stopping = false
    private let log: FileHandle?

    static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/textup.log")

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

    /// Runs with its own event handler (CLI requests). Returns the run id, for cancel(id:).
    @discardableResult
    func run(system: String, text: String, handler: @escaping (Event) -> Void) -> Int {
        nextExternalId += 1
        let id = nextExternalId
        handlers[id] = handler
        run(id: id, system: system, text: text)
        return id
    }

    var isRunning: Bool { proc != nil }
    var pid: Int32? { proc?.processIdentifier }

    /// Asks the sidecar for its state; calls back with nil if it doesn't answer within a second.
    func status(_ done: @escaping (Status?) -> Void) {
        guard proc != nil else { return done(nil) }
        statusWaiters.append(done)
        if statusWaiters.count == 1 { write(["type": "status"]) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.finishStatus(nil) }
    }

    private func finishStatus(_ s: Status?) {
        let waiters = statusWaiters
        statusWaiters = []
        waiters.forEach { $0(s) }
    }

    /// Asks for the Claude login; nil when it's unknown (no sidecar, no claude CLI, no answer in time).
    func auth(_ done: @escaping (ClaudeAuth?) -> Void) {
        guard proc != nil else { return done(nil) }
        authWaiters.append(done)
        if authWaiters.count == 1 { write(["type": "auth"]) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.finishAuth(nil) }
    }

    private func finishAuth(_ a: ClaudeAuth?) {
        let waiters = authWaiters
        authWaiters = []
        waiters.forEach { $0(a) }
    }

    /// Opens Claude's sign-in page in the browser; calls back with success and an error message.
    /// A new login replaces one that is still waiting.
    func login(_ done: @escaping (Bool, String) -> Void) {
        finishLogin(false, "已重新開始登入")
        if proc == nil { start() }
        guard proc != nil else { return done(false, "sidecar 沒在執行") }
        loginWaiter = done
        write(["type": "login"])
    }

    func cancelLogin() {
        guard loginWaiter != nil else { return }
        loginWaiter = nil
        write(["type": "login-cancel"])
    }

    private func finishLogin(_ ok: Bool, _ message: String) {
        let w = loginWaiter
        loginWaiter = nil
        w?(ok, message)
    }

    func cancel(id: Int) {
        handlers[id] = nil
        write(["type": "cancel", "id": id])
    }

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
                  let type = obj["type"] as? String else { continue }
            if type == "status" {
                finishStatus(Status(spare: obj["spare"] as? String ?? "none", runs: obj["runs"] as? Int ?? 0,
                                    claude: obj["claude"] as? String))
                continue
            }
            if type == "auth" {
                finishAuth((obj["loggedIn"] as? Bool).map {
                    ClaudeAuth(loggedIn: $0, method: obj["method"] as? String, plan: obj["plan"] as? String)
                })
                continue
            }
            if type == "login" {
                finishLogin(obj["ok"] as? Bool ?? false, obj["message"] as? String ?? "")
                continue
            }
            guard let id = obj["id"] as? Int else { continue }
            switch type {
            case "delta": dispatch(.delta(id, obj["text"] as? String ?? ""), id: id)
            case "done": dispatch(.done(id, obj["ms"] as? Int ?? 0, obj["warm"] as? Bool ?? false), id: id)
            case "error": dispatch(.error(id, obj["message"] as? String ?? "unknown error", auth: obj["auth"] as? Bool ?? false), id: id)
            default: break
            }
        }
    }

    private func dispatch(_ e: Event, id: Int) {
        guard let h = handlers[id] else { return onEvent?(e) ?? () }
        if case .delta = e {} else { handlers[id] = nil }
        h(e)
    }

    /// Fails every in-flight handler run (sidecar died / couldn't start).
    private func failHandlers(_ msg: String) {
        let hs = handlers
        handlers = [:]
        for (id, h) in hs { h(.error(id, msg, auth: false)) }
    }

    private func exited() {
        proc = nil
        stdin = nil
        finishStatus(nil)
        finishAuth(nil)
        finishLogin(false, "sidecar 結束了")
        let msg = "sidecar 結束了，詳見 ~/Library/Logs/textup.log"
        failHandlers(msg)
        guard !stopping else { return }
        onEvent?(.error(-1, msg, auth: false))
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
        failHandlers(msg)
        onEvent?(.error(-1, msg, auth: false))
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
