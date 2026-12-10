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

    func applicationDidFinishLaunching(_ notification: Notification) {
        Config.installDefaults()
        reloadIfNeeded(force: true)
        bridge = Bridge(config: config)
        panel = PanelController(config: config, bridge: bridge)
        bridge.start()
        setupStatusItem()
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
    }

    func applicationWillTerminate(_ notification: Notification) {
        bridge.stop()
    }

    /// fanyi://?text=...  (or fanyi://translate?text=... to pick a mode)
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
                ? "選取即翻譯需要權限：System Settings → Privacy & Security → Accessibility 打開 Fanyi" : nil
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
            b.image = NSImage(systemSymbolName: "character.bubble", accessibilityDescription: "Fanyi")
            b.image?.isTemplate = true
        }
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(item("Open", #selector(openPanel)))
        menu.addItem(.separator())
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
