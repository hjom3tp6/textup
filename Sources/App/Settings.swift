import AppKit
import ServiceManagement
import SwiftUI

/// State behind the settings window. ~/.config/textup stays the only place settings live: every change is
/// written there right away, and refresh() picks up what the CLI, Claude or an editor changed.
final class SettingsModel: ObservableObject {
    @Published private(set) var config = Config()
    /// Modes in the config, in order (the first is the default), and mode files that aren't in it.
    @Published private(set) var enabled: [String] = []
    @Published private(set) var disabled: [String] = []
    @Published private(set) var selection: String?
    @Published var prompt = "" { didSet { if prompt != oldValue { promptChanged() } } }
    @Published private(set) var loginItem = false
    @Published private(set) var recording = false
    @Published private(set) var auth: ClaudeAuth?
    @Published private(set) var loggingIn = false
    @Published private(set) var loginError: String?
    @Published var error: String?

    /// Called after a write, so the app applies it.
    var onSaved: (() -> Void)?
    /// The app lets go of the global hotkey while a new one is being recorded.
    var onRecording: ((Bool) -> Void)?
    var hotkeyError: (() -> String?)?
    var fetchAuth: ((@escaping (ClaudeAuth?) -> Void) -> Void)?
    var startLogin: ((@escaping (Bool, String) -> Void) -> Void)?
    var stopLogin: (() -> Void)?

    private let defaultModes: URL?
    /// The selected mode's prompt as last read or written; differs from `prompt` while there are unsaved edits.
    private var savedPrompt = ""
    private var pendingSave: DispatchWorkItem?

    init(defaultModes: URL?) {
        self.defaultModes = defaultModes
        refresh()
    }

    // MARK: loading

    func refresh() {
        config = Config.load()
        enabled = config.modeNames
        disabled = ConfigFile.modeFiles().filter { !enabled.contains($0) }
        loginItem = SMAppService.mainApp.status == .enabled
        if let s = selection, enabled.contains(s) || disabled.contains(s) {
            if prompt == savedPrompt { loadPrompt() } // keep edits that aren't saved yet
        } else {
            selection = enabled.first
            loadPrompt()
        }
    }

    private func loadPrompt() {
        savedPrompt = selection.flatMap(Config.readMode) ?? ""
        prompt = savedPrompt
    }

    // MARK: general settings

    func set(_ key: String, _ value: String) {
        write { try ConfigFile.set(key, value) }
    }

    private func write(_ body: () throws -> Void) {
        do {
            try body()
            error = nil
        } catch {
            self.error = "寫入設定失敗：\(error.localizedDescription)"
        }
        refresh()
        onSaved?()
    }

    func setLoginItem(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            error = nil
        } catch {
            self.error = "開機自動啟動設定失敗：\(error.localizedDescription)"
        }
        loginItem = SMAppService.mainApp.status == .enabled
    }

    func refreshAuth() {
        fetchAuth? { [weak self] a in
            self?.auth = a
            if a?.loggedIn == true { self?.loginError = nil }
        }
    }

    func logIn() {
        loggingIn = true
        loginError = nil
        startLogin? { [weak self] ok, message in
            self?.loggingIn = false
            self?.loginError = ok ? nil : message
            self?.refreshAuth()
        }
    }

    func cancelLogin() {
        loggingIn = false
        stopLogin?()
    }

    func setRecording(_ on: Bool) {
        guard recording != on else { return }
        recording = on
        onRecording?(on)
    }

    // MARK: modes

    func select(_ name: String?) {
        guard name != selection else { return }
        flush()
        selection = name
        loadPrompt()
    }

    func move(from: IndexSet, to: Int) {
        var names = enabled
        names.move(fromOffsets: from, toOffset: to)
        guard names != enabled else { return }
        write { try ConfigFile.setModes(names) }
    }

    func canDisable(_ name: String) -> Bool { enabled != [name] }

    func setEnabled(_ name: String, _ on: Bool) {
        guard on != enabled.contains(name), on || canDisable(name) else { return }
        let names = on ? enabled + [name] : enabled.filter { $0 != name }
        write { try ConfigFile.setModes(names) }
    }

    /// Why a mode can't get this name, or nil when it can.
    func nameProblem(_ name: String) -> String? {
        if !ConfigFile.isValidModeName(name) { return ConfigFile.modeNameRule }
        // The default macOS file system ignores case.
        if (enabled + disabled).contains(where: { $0.lowercased() == name.lowercased() }) { return "已經有這個模式" }
        return nil
    }

    func add(_ name: String, prompt: String) {
        guard nameProblem(name) == nil else { return }
        flush()
        write {
            try ConfigFile.writeMode(name, prompt)
            try ConfigFile.setModes(enabled + [name])
        }
        select(name)
    }

    func delete(_ name: String) {
        guard canDisable(name) else { return }
        if name == selection {
            pendingSave?.cancel()
            savedPrompt = prompt
        }
        write {
            if enabled.contains(name) { try ConfigFile.setModes(enabled.filter { $0 != name }) }
            let url = Config.modeFile(name)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
        }
    }

    // MARK: prompt

    private func promptChanged() {
        pendingSave?.cancel()
        guard prompt != savedPrompt else { return }
        let w = DispatchWorkItem { [weak self] in self?.flush() }
        pendingSave = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }

    var promptIsEmpty: Bool { prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Saves pending prompt edits. An empty prompt is never saved: the mode would stop working.
    func flush() {
        pendingSave?.cancel()
        pendingSave = nil
        guard let name = selection, prompt != savedPrompt, !promptIsEmpty else { return }
        do {
            try ConfigFile.writeMode(name, prompt)
            savedPrompt = prompt
            error = nil
        } catch {
            self.error = "寫入提示詞失敗：\(error.localizedDescription)"
            return
        }
        onSaved?()
    }

    /// The shipped prompt of a built-in mode.
    func original(_ name: String) -> String? {
        guard let url = defaultModes?.appendingPathComponent("\(name).md"),
              let s = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func restoreOriginal() {
        guard let name = selection, let o = original(name) else { return }
        prompt = o
        flush()
    }
}

/// Owns the window. Created on first use, so it costs nothing until then.
final class SettingsController: NSObject, NSWindowDelegate {
    let model: SettingsModel
    private var window: NSWindow?
    private var previousApp: NSRunningApplication?

    init(model: SettingsModel) { self.model = model }

    func show() {
        model.refresh()
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = front }
        let w = window ?? makeWindow()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func flush() { model.flush() }

    private func makeWindow() -> NSWindow {
        // Prompts are plain text: no curly quotes or long dashes.
        UserDefaults.standard.register(defaults: ["NSAutomaticQuoteSubstitutionEnabled": false,
                                                  "NSAutomaticDashSubstitutionEnabled": false])
        let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
        w.title = "TextUp 設定"
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.setContentSize(NSSize(width: 680, height: 460))
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        return w
    }

    func windowDidBecomeKey(_ notification: Notification) {
        model.refresh()
        model.refreshAuth()
    }

    func windowDidResignKey(_ notification: Notification) {
        model.setRecording(false)
        model.flush()
    }

    func windowWillClose(_ notification: Notification) {
        model.setRecording(false)
        model.flush()
        // No Dock icon, so macOS wouldn't give the focus back by itself.
        if NSApp.isActive { previousApp?.activate() }
        previousApp = nil
    }
}

// MARK: views

struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                ModesView(model: model).tabItem { Text("模式") }
                GeneralView(model: model).tabItem { Text("一般") }
            }
            if let e = model.error ?? model.config.warnings.first {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
            }
        }
        .padding(14)
        .frame(minWidth: 580, minHeight: 400)
    }
}

struct ModesView: View {
    @ObservedObject var model: SettingsModel
    @State private var adding = false
    @State private var deleting = false
    @State private var restoring = false

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                List(selection: Binding(get: { model.selection }, set: { if let n = $0 { model.select(n) } })) {
                    Section("拖曳排序，第一個是預設") {
                        ForEach(model.enabled, id: \.self) { row($0, on: true) }
                            .onMove { model.move(from: $0, to: $1) }
                    }
                    if !model.disabled.isEmpty {
                        Section("停用") {
                            ForEach(model.disabled, id: \.self) { row($0, on: false) }
                        }
                    }
                }
                .listStyle(.bordered)
                HStack {
                    Button { adding = true } label: { Label("新增模式", systemImage: "plus") }
                    Spacer()
                    Button { deleting = true } label: { Image(systemName: "trash") }
                        .help("刪除選取的模式")
                        .disabled(model.selection.map { !model.canDisable($0) } ?? true)
                }
            }
            .frame(width: 210)
            editor
        }
        .padding(12)
        .sheet(isPresented: $adding) { AddModeView(model: model) }
        .confirmationDialog("刪除模式「\(model.selection ?? "")」？", isPresented: $deleting) {
            Button("移到垃圾桶", role: .destructive) { if let n = model.selection { model.delete(n) } }
            Button("取消", role: .cancel) {}
        }
    }

    private func row(_ name: String, on: Bool) -> some View {
        HStack {
            Toggle("啟用 \(name)", isOn: Binding(get: { on }, set: { model.setEnabled(name, $0) }))
                .labelsHidden().toggleStyle(.checkbox)
                .disabled(on && !model.canDisable(name))
            Text(name).foregroundStyle(on ? .primary : .secondary).lineLimit(1)
            Spacer()
            if on && name == model.enabled.first { Text("預設").font(.caption).foregroundStyle(.secondary) }
        }
        .tag(name)
    }

    @ViewBuilder private var editor: some View {
        if let name = model.selection {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(name) 的提示詞").font(.headline)
                PromptEditor(text: $model.prompt)
                HStack {
                    Text(model.promptIsEmpty ? "提示詞是空的，不會儲存" : "自動儲存，下次翻譯就會套用")
                        .font(.caption).foregroundStyle(model.promptIsEmpty ? .orange : .secondary)
                    Spacer()
                    if let o = model.original(name),
                       o != model.prompt.trimmingCharacters(in: .whitespacesAndNewlines) {
                        Button("還原預設提示詞…") { restoring = true }
                    }
                }
                .frame(height: 22)
            }
            .confirmationDialog("還原「\(name)」的預設提示詞？", isPresented: $restoring) {
                Button("還原") { model.restoreOriginal() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("你改過的內容會被蓋掉。")
            }
        }
    }
}

struct PromptEditor: View {
    @Binding var text: String
    var body: some View {
        TextEditor(text: $text)
            .font(.body).scrollContentBackground(.hidden).padding(6)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
    }
}

struct AddModeView: View {
    @ObservedObject var model: SettingsModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var prompt = ""

    var body: some View {
        let n = name.trimmingCharacters(in: .whitespaces)
        let problem = n.isEmpty ? nil : model.nameProblem(n)
        VStack(alignment: .leading, spacing: 10) {
            Text("新增模式").font(.headline)
            TextField("名稱，例如 polite-en", text: $name)
            if let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
            Text("提示詞：告訴 Claude 要怎麼處理文字，例如「改寫成簡短、有禮貌的英文工作信」")
                .font(.callout).foregroundStyle(.secondary)
            PromptEditor(text: $prompt).frame(height: 150)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("新增") {
                    model.add(n, prompt: prompt)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(n.isEmpty || problem != nil
                          || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 420)
    }
}

struct GeneralView: View {
    @ObservedObject var model: SettingsModel

    private static let models = [
        ("claude-sonnet-5-6", "Sonnet 5.6（建議）"),
        ("claude-haiku-5-5", "Haiku 5.5"),
        ("claude-opus-5-6", "Opus 5.6"),
    ]

    var body: some View {
        let c = model.config
        Form {
            LabeledContent("Claude 帳號") { AccountField(model: model) }
            LabeledContent("快捷鍵") {
                VStack(alignment: .trailing, spacing: 4) {
                    HotkeyField(model: model)
                    if let e = model.hotkeyError?() {
                        Text(e).font(.caption).foregroundStyle(.orange)
                    } else if Hotkey.firesWhileTyping(c.hotkey) {
                        Text("按住 Shift 打字時會誤觸").font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            Picker("模型", selection: Binding(get: { c.model }, set: { model.set("model", $0) })) {
                ForEach(Self.models, id: \.0) { Text($0.1).tag($0.0) }
                if !Self.models.contains(where: { $0.0 == c.model }) { Text(c.model).tag(c.model) }
            }
            Picker("按 Enter 時", selection: Binding(get: { c.onAccept }, set: { model.set("on-accept", $0) })) {
                Text("貼回原本的 app").tag("paste")
                Text("只複製").tag("copy")
            }
            Toggle("按快捷鍵時帶入選取的文字",
                   isOn: Binding(get: { c.grabSelection }, set: { model.set("grab-selection", $0 ? "true" : "false") }))
            Stepper("字級　\(Int(c.fontSize))",
                    value: Binding(get: { Int(c.fontSize) }, set: { model.set("font-size", String($0)) }), in: 10...32)
            Toggle("開機自動啟動", isOn: Binding(get: { model.loginItem }, set: { model.setLoginItem($0) }))
            LabeledContent("其他設定") {
                Button("打開設定檔…") { NSWorkspace.shared.open(Config.file) }
            }
        }
        .formStyle(.grouped)
    }
}

struct AccountField: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            if model.loggingIn {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("在瀏覽器完成登入…").foregroundStyle(.secondary)
                    Button("取消") { model.cancelLogin() }
                }
            } else if let a = model.auth {
                if a.loggedIn {
                    Text(a.isSubscription ? "已登入\(a.plan.map { "（\($0.capitalized)）" } ?? "")" : "已登入（不是訂閱帳號）")
                        .foregroundStyle(a.isSubscription ? Color.secondary : .orange)
                } else {
                    HStack {
                        Text("未登入").foregroundStyle(.orange)
                        Button("登入 Claude") { model.logIn() }
                    }
                }
            } else {
                Text("無法確認").foregroundStyle(.secondary)
            }
            if let e = model.loginError { Text(e).font(.caption).foregroundStyle(.orange) }
        }
    }
}

/// Click, then press the new combination. Esc or losing focus cancels.
struct HotkeyField: View {
    @ObservedObject var model: SettingsModel
    @State private var monitor: Any?
    @State private var hint = ""

    var body: some View {
        Button { model.setRecording(!model.recording) } label: {
            Text(model.recording ? (hint.isEmpty ? "按下新的快捷鍵…" : hint) : Hotkey.display(model.config.hotkey))
                .frame(minWidth: 130)
        }
        .onChange(of: model.recording) { _, on in on ? start() : stop() }
        .onDisappear { model.setRecording(false); stop() }
    }

    private func start() {
        hint = ""
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            let f = e.modifierFlags
            if e.keyCode == 53, f.isDisjoint(with: [.command, .control, .option, .shift]) { // esc
                model.setRecording(false)
            } else if let s = Hotkey.spec(keyCode: UInt32(e.keyCode), cmd: f.contains(.command), ctrl: f.contains(.control),
                                          option: f.contains(.option), shift: f.contains(.shift)) {
                model.setRecording(false)
                model.set("hotkey", s)
            } else {
                hint = "要搭配 ⌘ ⌃ ⌥ 或 ⇧"
            }
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
