import AppKit

/// Borderless, non-activating panel: the source app stays frontmost, so pasting back is instant.
final class Panel: NSPanel {
    var onKeyEquivalent: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onKeyEquivalent?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// Input box that reports pastes (⌘V, Edit menu, right-click), so pasting runs right away.
private final class InputTextView: NSTextView {
    var onPaste: (() -> Void)?
    override func paste(_ sender: Any?) {
        super.paste(sender)
        onPaste?()
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class PanelController: NSObject, NSTextViewDelegate, NSWindowDelegate {
    private enum State { case idle, running, done, failed }

    private let panel: Panel
    private let root = FlippedView()
    private let header = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let footer = NSTextField(labelWithString: "")
    private let separator = NSBox()
    private let inputScroll = NSScrollView()
    private let input = InputTextView()
    private let outputScroll = NSScrollView()
    private let output = NSTextView()

    private var config: Config
    private let bridge: Bridge
    private var modeIndex = 0
    private var state = State.idle
    private var runId = 0
    private var activeId: Int?
    private var lastInput = ""
    private var lastMode = -1
    private var result = ""
    private var started = Date()
    private var sourceApp: NSRunningApplication?
    private var notice: String?
    /// Enter / ⌘↵ pressed while the result is still streaming: accept when it's done (value = copyOnly).
    private var pendingAccept: Bool?
    /// Size the user dragged the panel to; nil = auto-fit to content. Kept until ⌘0 or app quit.
    private var userSize: NSSize?
    /// ⌘+ / ⌘- font-size offset for this app session.
    private var zoom: CGFloat = 0

    private let pad: CGFloat = 16

    init(config: Config, bridge: Bridge) {
        self.config = config
        self.bridge = bridge
        panel = Panel(contentRect: NSRect(x: 0, y: 0, width: config.width, height: 120),
                      styleMask: [.borderless, .resizable, .nonactivatingPanel, .fullSizeContentView],
                      backing: .buffered, defer: false)
        super.init()
        setupWindow()
        bridge.onEvent = { [weak self] e in self?.handle(e) }
    }

    var isVisible: Bool { panel.isVisible }

    func apply(config: Config) {
        self.config = config
        modeIndex = min(modeIndex, config.modes.count - 1)
        applyFont()
    }

    private func applyFont() {
        input.font = font
        input.typingAttributes = [.font: font, .foregroundColor: NSColor.labelColor]
        input.setValue(NSAttributedString(string: "貼上就翻譯，或打字後按 Enter", attributes: [
            .foregroundColor: NSColor.placeholderTextColor, .font: font,
        ]), forKey: "placeholderAttributedString")
        if let ts = output.textStorage, ts.length > 0 {
            ts.addAttributes([.font: font, .paragraphStyle: outputStyle], range: NSRange(location: 0, length: ts.length))
        }
        if panel.isVisible { relayout() }
    }

    private func setZoom(_ z: CGFloat) {
        zoom = max(10 - config.fontSize, min(z, 32 - config.fontSize))
        applyFont()
    }

    // MARK: show / hide

    func show(prefill: String?, source: NSRunningApplication?, mode: String? = nil, notice: String? = nil) {
        sourceApp = source
        cancelRun()
        state = .idle
        result = ""
        lastInput = ""
        lastMode = -1
        modeIndex = mode.flatMap { m in config.modes.firstIndex { $0.name == m } } ?? 0
        self.notice = notice ?? config.warnings.first
        input.string = prefill ?? ""
        output.string = ""
        position()
        relayout()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(input)
        input.setSelectedRange(NSRange(location: (input.string as NSString).length, length: 0))
        if let p = prefill, !p.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { run() }
    }

    func hide() {
        cancelRun()
        panel.orderOut(nil)
    }

    // MARK: actions

    private func enter() {
        if isCurrentResult(), state == .done || state == .running {
            accept(copyOnly: false)
        } else if !currentInput.isEmpty {
            run()
        }
    }

    /// The output belongs to what's in the input box now (same text, same mode).
    private func isCurrentResult() -> Bool {
        currentInput == lastInput && modeIndex == lastMode
    }

    private var currentInput: String { input.string.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func run() {
        let text = currentInput
        guard !text.isEmpty, config.modes.indices.contains(modeIndex) else { return }
        cancelRun()
        runId += 1
        activeId = runId
        lastInput = text
        lastMode = modeIndex
        result = ""
        state = .running
        pendingAccept = nil
        notice = nil
        started = Date()
        setOutput("…", color: .tertiaryLabelColor)
        relayout()
        bridge.run(id: runId, system: config.modes[modeIndex].prompt, text: text)
    }

    private func cancelRun() {
        if let id = activeId, state == .running { bridge.cancel(id: id) }
        activeId = nil
    }

    private func accept(copyOnly: Bool) {
        if state == .running, isCurrentResult() {
            pendingAccept = copyOnly
            return
        }
        let text = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard state == .done, !text.isEmpty else { return }
        SystemIO.setClipboard(text)
        let wantPaste = !copyOnly && config.onAccept == "paste"
        if wantPaste && !SystemIO.trusted {
            SystemIO.promptAccessibility()
            notice = "已複製。自動貼上需要 System Settings → Privacy & Security → Accessibility 允許 Fanyi"
            relayout()
            return
        }
        let source = sourceApp
        hide()
        guard wantPaste else { return }
        source?.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { SystemIO.paste() }
    }

    private func cycleMode(_ step: Int) {
        guard config.modes.count > 1 else { return }
        selectMode((modeIndex + step + config.modes.count) % config.modes.count)
    }

    private func selectMode(_ i: Int) {
        guard config.modes.indices.contains(i), i != modeIndex else { return }
        modeIndex = i
        if state != .idle, !currentInput.isEmpty { run() } else { relayout() }
    }

    // MARK: bridge events

    private func handle(_ e: Bridge.Event) {
        switch e {
        case let .delta(id, text):
            guard id == activeId else { return }
            if result.isEmpty {
                let trimmed = String(text.drop(while: { $0.isWhitespace }))
                guard !trimmed.isEmpty else { return }
                result = trimmed
                setOutput(result, color: .labelColor)
            } else {
                result += text
                output.textStorage?.append(NSAttributedString(string: text, attributes: outputAttrs(.labelColor)))
            }
            // Follow the stream only if the reader hasn't scrolled up to read earlier paragraphs.
            let visible = outputScroll.documentVisibleRect
            let following = visible.maxY >= output.frame.height - visible.height * 0.25
            relayout()
            if following { output.scrollToEndOfDocument(nil) }
        case let .done(id, ms, warm):
            guard id == activeId else { return }
            state = .done
            activeId = nil
            status.stringValue = "\(shortModel) · \(String(format: "%.2fs", Double(ms) / 1000))\(warm ? "" : " cold")"
            relayout()
            if let copyOnly = pendingAccept {
                pendingAccept = nil
                accept(copyOnly: copyOnly)
            }
        case let .error(id, message):
            guard id == activeId || id == -1 else { return }
            if id == -1 && state != .running { notice = message; relayout(); return }
            state = .failed
            activeId = nil
            pendingAccept = nil
            setOutput(message, color: .systemRed)
            relayout()
        }
    }

    // MARK: NSTextViewDelegate

    func textView(_ textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { return false }
            enter()
            return true
        case #selector(NSResponder.insertTab(_:)):
            cycleMode(1)
            return true
        case #selector(NSResponder.insertBacktab(_:)):
            cycleMode(-1)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            hide()
            return true
        default:
            return false
        }
    }

    func textDidChange(_ notification: Notification) {
        relayout()
    }

    func windowDidResignKey(_ notification: Notification) {
        if panel.isVisible { hide() }
    }

    func windowDidResize(_ notification: Notification) {
        guard panel.inLiveResize else { return } // our own setFrame calls also land here
        userSize = panel.frame.size
        relayout()
    }

    private func keyEquivalent(_ e: NSEvent) -> Bool {
        let flags = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command) else { return false }
        if e.keyCode == 36 || e.keyCode == 76 { accept(copyOnly: true); return true } // ⌘↵
        let key = e.charactersIgnoringModifiers?.lowercased() ?? ""
        let action: Selector?
        switch key {
        case "c": action = #selector(NSText.copy(_:))
        case "v": action = #selector(NSText.paste(_:))
        case "x": action = #selector(NSText.cut(_:))
        case "a": action = #selector(NSText.selectAll(_:))
        case "z": action = flags.contains(.shift) ? Selector(("redo:")) : Selector(("undo:"))
        case "w": hide(); return true
        case "=", "+": setZoom(zoom + 1); return true
        case "-": setZoom(zoom - 1); return true
        case "0":
            userSize = nil
            setZoom(0)
            position()
            relayout()
            return true
        default:
            if let n = Int(key), n >= 1, n <= 9 { selectMode(n - 1); return true }
            action = nil
        }
        guard let action else { return false }
        return NSApp.sendAction(action, to: nil, from: self)
    }

    // MARK: layout

    private var font: NSFont { .systemFont(ofSize: config.fontSize + zoom) }

    /// Looser lines so a whole translated article stays readable (paragraphs are already split by blank lines).
    private var outputStyle: NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineHeightMultiple = 1.25
        return p
    }
    private var shortModel: String { config.model.replacingOccurrences(of: "claude-", with: "") }

    private func setupWindow() {
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.delegate = self
        panel.minSize = NSSize(width: 360, height: 160)
        panel.onKeyEquivalent = { [weak self] e in self?.keyEquivalent(e) ?? false }

        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]
        panel.contentView = effect
        root.autoresizingMask = [.width, .height]
        effect.addSubview(root)

        for l in [header, status, footer] {
            l.font = .systemFont(ofSize: 11, weight: .medium)
            l.textColor = .secondaryLabelColor
            l.lineBreakMode = .byTruncatingTail
            root.addSubview(l)
        }
        status.alignment = .right
        footer.textColor = .tertiaryLabelColor
        separator.boxType = .separator
        root.addSubview(separator)

        setupTextView(input, in: inputScroll, editable: true)
        input.onPaste = { [weak self] in self?.run() }
        setupTextView(output, in: outputScroll, editable: false)
        output.defaultParagraphStyle = outputStyle
        applyFont()
    }

    private func setupTextView(_ tv: NSTextView, in scroll: NSScrollView, editable: Bool) {
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        tv.isEditable = editable
        tv.isSelectable = true
        tv.isRichText = false
        tv.importsGraphics = false
        tv.drawsBackground = false
        tv.font = font
        tv.textColor = .labelColor
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = true
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        tv.allowsUndo = editable
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.delegate = self
        scroll.documentView = tv
        root.addSubview(scroll)
    }

    private func outputAttrs(_ color: NSColor) -> [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: color, .paragraphStyle: outputStyle]
    }

    private func setOutput(_ s: String, color: NSColor) {
        output.textStorage?.setAttributedString(NSAttributedString(string: s, attributes: outputAttrs(color)))
    }

    private func textHeight(_ tv: NSTextView, width: CGFloat) -> CGFloat {
        guard let lm = tv.layoutManager, let tc = tv.textContainer else { return 0 }
        tc.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        lm.ensureLayout(for: tc)
        return max(ceil(lm.usedRect(for: tc).height), ceil(lm.defaultLineHeight(for: font)))
    }

    private func position() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let vf = screen?.visibleFrame else { return }
        let w = min(userSize?.width ?? config.width, vf.width)
        let h = min(userSize?.height ?? panel.frame.height, vf.height)
        // Top sits 20% down the screen, but a tall (user-sized) panel moves up so it stays on screen.
        let y = max(vf.minY, vf.maxY - vf.height * 0.2 - h)
        panel.setFrame(NSRect(x: vf.midX - w / 2, y: y, width: w, height: h), display: false)
    }

    private func relayout() {
        let w = userSize?.width ?? config.width
        let inner = w - pad * 2
        let lineH = ceil(NSLayoutManager().defaultLineHeight(for: font))
        let maxScreen = (panel.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
        var y: CGFloat = 12

        header.attributedStringValue = modesLabel()
        if state == .running { status.stringValue = "\(shortModel) · …" }
        if state == .idle { status.stringValue = shortModel }
        header.frame = NSRect(x: pad, y: y, width: inner * 0.7, height: 15)
        status.frame = NSRect(x: pad + inner * 0.7, y: y, width: inner * 0.3, height: 15)
        y += 15 + 10

        let showOutput = state != .idle
        let footerH: CGFloat = 15 + 10
        let inText = textHeight(input, width: inner)
        let inH: CGFloat
        if let size = userSize {
            // Fixed size: the input gets at most 30% of the free space (all of it when idle), the output fills the rest.
            let free = max(lineH * 2, size.height - y - 12 - footerH - (showOutput ? 1 + 12 + 12 : 0))
            inH = showOutput ? min(inText, max(lineH * 2, free * 0.3)) : free
        } else {
            inH = min(inText, lineH * 8)
        }
        inputScroll.frame = NSRect(x: pad, y: y, width: inner, height: inH)
        y += inH + 12

        separator.isHidden = !showOutput
        outputScroll.isHidden = !showOutput
        if showOutput {
            separator.frame = NSRect(x: pad, y: y, width: inner, height: 1)
            y += 1 + 12
            let outText = textHeight(output, width: inner)
            let outH = userSize.map { max(lineH * 2, $0.height - y - 12 - footerH) }
                ?? min(outText, max(lineH * 4, maxScreen * 0.6 - y))
            outputScroll.frame = NSRect(x: pad, y: y, width: inner, height: outH)
            y += outH + 12
        }

        footer.stringValue = footerText()
        footer.textColor = notice == nil ? .tertiaryLabelColor : .systemOrange
        footer.frame = NSRect(x: pad, y: y, width: inner, height: 15)
        y += footerH

        let f = panel.frame
        if !panel.inLiveResize {
            panel.setFrame(NSRect(x: f.minX, y: f.maxY - y, width: w, height: y), display: true)
        }
        root.frame = NSRect(x: 0, y: 0, width: w, height: y)
    }

    private func modesLabel() -> NSAttributedString {
        let s = NSMutableAttributedString()
        for (i, m) in config.modes.enumerated() {
            if i > 0 { s.append(NSAttributedString(string: "   ")) }
            let on = i == modeIndex
            s.append(NSAttributedString(string: m.name.uppercased(), attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: on ? .bold : .medium),
                .foregroundColor: on ? NSColor.controlAccentColor : NSColor.secondaryLabelColor,
                .kern: 0.6,
            ]))
        }
        return s
    }

    private func footerText() -> String {
        if let notice { return notice }
        let accept = config.onAccept == "paste" ? "貼上" : "複製"
        let tab = config.modes.count > 1 ? "   ⇥ 切換模式" : ""
        if state == .done || state == .running, isCurrentResult() {
            return "↵ \(accept)   ⌘↵ 複製\(tab)   ⌘± 字級   esc 關閉"
        }
        return "⌘V 貼上即翻譯   ↵ 執行   ⇧↵ 換行\(tab)   esc 關閉"
    }
}
