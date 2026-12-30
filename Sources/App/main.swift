import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var config = Config()
    private var stamp = Date.distantPast
    private var bridge: Bridge!
    private var panel: PanelController!
    private var statusItem: NSStatusItem!
    private var loginItem: NSMenuItem!
    private var hotkeyError: String?
    private let control = ControlServer()
    private lazy var settings = makeSettings()
    private var settingsLoaded = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        Config.installDefaults(from: Bundle.main.resourceURL)
        reloadIfNeeded(force: true)
        bridge = Bridge(config: config)
        panel = PanelController(config: config, bridge: bridge)
        bridge.start()
        setupStatusItem()
        setupMainMenu()
        ClipboardWatcher.shared.start()

        Hotkey.shared.onPress = { [weak self] in self?.hotkeyPressed() }
        registerHotkey()

        if config.grabSelection || config.onAccept == "paste", !SystemIO.trusted {
            SystemIO.promptAccessibility()
        }
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.bridge.warm() }

        control.onRequest = { [weak self] req, client in self?.handle(req, client) }
        if let e = control.start() { bridge.note("control socket: \(e)") }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if settingsLoaded { settings.flush() }
        control.stop()
        bridge.stop()
    }

    /// Opening the app again (Finder, Launchpad, Spotlight) shows the settings: it has no other window or Dock icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        settings.show()
        return false
    }

    private func makeSettings() -> SettingsController {
        settingsLoaded = true
        let model = SettingsModel(defaultModes: Bundle.main.resourceURL?.appendingPathComponent("defaults/modes"))
        model.onSaved = { [weak self] in self?.reloadConfig() }
        model.onRecording = { [weak self] on in
            // Otherwise pressing the current hotkey opens the panel instead of being recorded.
            if on { Hotkey.shared.unregister() } else { self?.registerHotkey() }
        }
        model.fetchAuth = { [weak self] done in self?.bridge.auth(done) }
        model.startLogin = { [weak self] done in self?.bridge.login(done) }
        model.stopLogin = { [weak self] in self?.bridge.cancelLogin() }
        model.hotkeyError = { [weak self] in self?.hotkeyError }
        return SettingsController(model: model)
    }

    // MARK: CLI (see IPC.swift for the protocol)

    private func handle(_ req: [String: Any], _ c: ControlServer.Client) {
        let cmd = req["cmd"] as? String ?? ""
        switch cmd {
        case "ping":
            c.ok(["pid": Int(ProcessInfo.processInfo.processIdentifier), "version": Self.version])
        case "status":
            if reloadIfNeeded() { applyConfig() }
            bridge.status { [weak self] s in self?.bridge.auth { auth in
                guard let self else { return }
                var sidecar: [String: Any] = ["running": self.bridge.isRunning]
                if let pid = self.bridge.pid { sidecar["pid"] = Int(pid) }
                if let s {
                    sidecar["spare"] = s.spare
                    sidecar["runs"] = s.runs
                    if let claude = s.claude { sidecar["claude"] = claude }
                }
                var login: [String: Any] = ["loggedIn": NSNull()]
                if let auth {
                    login = ["loggedIn": auth.loggedIn, "method": auth.method ?? NSNull(), "plan": auth.plan ?? NSNull()]
                }
                c.ok([
                    "pid": Int(ProcessInfo.processInfo.processIdentifier),
                    "version": Self.version,
                    "hotkey": self.config.hotkey,
                    "hotkeyError": self.hotkeyError ?? NSNull(),
                    "model": self.config.model,
                    "effort": self.config.effort,
                    "modes": self.config.modes.map(\.name),
                    "warnings": self.config.warnings,
                    "accessibility": SystemIO.trusted,
                    "loginItem": SMAppService.mainApp.status == .enabled,
                    "sidecar": sidecar,
                    "login": login,
                ])
            } }
        case "run":
            if reloadIfNeeded() { applyConfig() }
            let text = (req["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return c.fail("沒有文字") }
            let system: String
            if let p = req["prompt"] as? String, !p.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                system = p
            } else if let name = req["mode"] as? String, !name.isEmpty {
                guard let p = config.modes.first(where: { $0.name == name })?.prompt ?? Config.readMode(name) else {
                    return c.fail("找不到模式 \(name)（\(Config.modeFile(name).path)）")
                }
                system = p
            } else {
                system = config.modes[0].prompt
            }
            let id = bridge.run(system: system, text: text) { e in
                switch e {
                case let .delta(_, t): c.send(["type": "delta", "text": t])
                case let .done(_, ms, warm): c.send(["type": "done", "ms": ms, "warm": warm])
                case let .error(_, m, auth): c.fail(auth ? "\(m)。執行 textup login 登入" : m)
                }
            }
            c.onClose = { [weak self] in self?.bridge.cancel(id: id) }
        case "show":
            if reloadIfNeeded() { applyConfig() }
            panel.show(prefill: req["text"] as? String, source: nil, mode: req["mode"] as? String)
            c.ok()
        case "login":
            bridge.auth { [weak self] auth in
                guard let self, !c.closed else { return }
                if auth?.loggedIn == true { return c.ok(["already": true]) }
                c.onClose = { [weak self] in self?.bridge.cancelLogin() }
                self.bridge.login { ok, message in
                    c.onClose = nil
                    ok ? c.ok() : c.fail(message)
                }
            }
        case "settings":
            settings.show()
            c.ok()
        case "hide":
            panel.hide()
            c.ok()
        case "toggle":
            hotkeyPressed()
            c.ok()
        case "reload":
            reloadIfNeeded(force: true)
            applyConfig()
            c.ok(["warnings": config.warnings])
        case "restart-sidecar":
            bridge.restart()
            c.ok()
        case "login-item":
            let svc = SMAppService.mainApp
            if let enable = req["enable"] as? Bool, enable != (svc.status == .enabled) {
                do {
                    if enable { try svc.register() } else { try svc.unregister() }
                } catch {
                    return c.fail("Launch at Login 設定失敗：\(error.localizedDescription)")
                }
            }
            c.ok(["enabled": svc.status == .enabled])
        case "quit":
            c.ok()
            DispatchQueue.main.async { NSApp.terminate(nil) }
        default:
            c.fail("不認得的指令 \(cmd)")
        }
    }

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    /// textup://?text=...  (or textup://translate?text=... to pick a mode)
    @objc private func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let s = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let comps = URLComponents(string: s) else { return }
        if reloadIfNeeded() { applyConfig() }
        let text = comps.queryItems?.first { $0.name == "text" }?.value
        panel.show(prefill: text, source: nil, mode: comps.host)
    }

    private func hotkeyPressed() {
        if panel.isVisible { return panel.hide() }
        if reloadIfNeeded() { applyConfig() }
        let source = NSWorkspace.shared.frontmostApplication
        let isSelf = source?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        guard config.grabSelection, !isSelf else {
            return panel.show(prefill: nil, source: source)
        }
        let t0 = Date()
        SystemIO.grabSelection(source: source?.processIdentifier, late: { [weak self] ms in
            self?.bridge.note("hotkey: ⌘C landed late (\(ms)ms) in \(source?.localizedName ?? "?"); clipboard restored")
        }) { [weak self] text, via in
            let text = text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? text : nil
            self?.bridge.note("hotkey: selection \(text?.count ?? 0) chars via \(via) from \(source?.localizedName ?? "?") in \(Int(Date().timeIntervalSince(t0) * 1000))ms")
            let notice = via == "no-permission"
                ? "選取即翻譯需要權限：System Settings → Privacy & Security → Accessibility 打開 TextUp" : nil
            self?.panel.show(prefill: text, source: source, notice: notice)
        }
    }

    /// Re-reads the config when the file or modes changed. Returns true if reloaded.
    @discardableResult
    private func reloadIfNeeded(force: Bool = false) -> Bool {
        let s = Config.stamp()
        guard force || s != stamp else { return false }
        stamp = s
        config = Config.load()
        return true
    }

    private func applyConfig() {
        panel.apply(config: config)
        bridge.update(config: config)
        registerHotkey()
        if settingsLoaded { settings.model.refresh() }
    }

    private func registerHotkey() {
        hotkeyError = Hotkey.shared.register(config.hotkey)
        if let e = hotkeyError { config.warnings.insert(e, at: 0) }
        panel?.apply(config: config)
    }

    // MARK: menu bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let b = statusItem.button {
            b.image = NSImage(systemSymbolName: "character.bubble", accessibilityDescription: "TextUp")
            b.image?.isTemplate = true
        }
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(item("Open", #selector(openPanel)))
        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(openSettings)))
        menu.addItem(item("Edit Config…", #selector(editConfig)))
        menu.addItem(item("Open Config Folder", #selector(openConfigFolder)))
        menu.addItem(item("Reload Config", #selector(reloadConfig)))
        menu.addItem(item("Restart Claude", #selector(restartClaude)))
        menu.addItem(item("Show Log", #selector(showLog)))
        menu.addItem(.separator())
        loginItem = item("Launch at Login", #selector(toggleLogin))
        menu.addItem(loginItem)
        menu.addItem(item("Quit", #selector(quit)))
        statusItem.menu = menu
    }

    /// Never visible (no Dock icon), but ⌘C / ⌘V / ⌘Z / ⌘W in the settings window come from here.
    private func setupMainMenu() {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let main = NSMenu()
        main.addItem(NSMenuItem()) // the app menu's slot
        let holder = NSMenuItem()
        holder.submenu = edit
        main.addItem(holder)
        NSApp.mainMenu = main
    }

    private func item(_ title: String, _ sel: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        return i
    }

    func menuWillOpen(_ menu: NSMenu) {
        menu.items.first?.title = "Open  (\(config.hotkey))"
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func openPanel() {
        // Menu clicks make us frontmost; there's nowhere sensible to paste back.
        panel.show(prefill: nil, source: nil)
    }

    @objc private func openSettings() { settings.show() }
    @objc private func editConfig() { NSWorkspace.shared.open(Config.file) }
    @objc private func openConfigFolder() { NSWorkspace.shared.open(Config.dir) }
    @objc private func showLog() { NSWorkspace.shared.open(Bridge.logURL) }
    @objc private func restartClaude() { bridge.restart() }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func reloadConfig() {
        reloadIfNeeded(force: true)
        applyConfig()
    }

    @objc private func toggleLogin() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled { try svc.unregister() } else { try svc.register() }
        } catch {
            let a = NSAlert()
            a.messageText = "Launch at Login 設定失敗"
            a.informativeText = error.localizedDescription
            a.runModal()
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
