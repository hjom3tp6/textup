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

/// Always overlay scrollers. The legacy style (default with a mouse) takes ~15pt from the text width, so lines
/// wrapped for the full width got clipped. AppKit resets the property, hence the override.
private final class OverlayScrollView: NSScrollView {
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }
}

/// The mode names on top: click one to switch to it.
private final class ModeLabel: NSTextField {
    var spans: [ClosedRange<CGFloat>] = [] { didSet { window?.invalidateCursorRects(for: self) } }
    var onSelect: ((Int) -> Void)?
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        if let i = spans.firstIndex(where: { $0.contains(x) }) { onSelect?(i) } else { window?.performDrag(with: event) }
    }
    override func resetCursorRects() {
        for s in spans {
            addCursorRect(NSRect(x: s.lowerBound, y: 0, width: s.upperBound - s.lowerBound, height: bounds.height),
                          cursor: .pointingHand)
        }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class PanelController: NSObject, NSTextViewDelegate, NSWindowDelegate {
    private enum State { case idle, running, done, failed }

    private let panel: Panel
    private let root = FlippedView()
    private let header = ModeLabel(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let footer = NSTextField(labelWithString: "")
    private let separator = NSBox()
    private let loginButton = NSButton(title: "", target: nil, action: nil)
    private let inputScroll = OverlayScrollView()
    private let input = InputTextView()
    private let outputScroll = OverlayScrollView()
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
    /// The last run failed because Claude isn't logged in: shows the login button.
    private var needsLogin = false
    /// Waiting for the browser login. The browser takes the focus, which hides the panel, so this holds
    /// what to bring back and run when it's done.
    private var resume: (text: String, mode: String, source: NSRunningApplication?)?
    /// Size the user dragged the panel to; nil = auto-fit to content. Kept until ⌘0 or app quit.
    private var userSize: NSSize?
    /// ⌘+ / ⌘- font-size offset for this app session.
    private var zoom: CGFloat = 0

    /// Auto width for the current text, picked when a run starts (never while streaming, so lines don't reflow).
    private var autoWidth: CGFloat
    /// The last finished translation, to show it again without another run.
    private struct Finished { let text, mode, prompt, model, effort, result: String }
    private var last: Finished?

    private let pad: CGFloat = 16
    private let maxInputLines: CGFloat = 8

    init(config: Config, bridge: Bridge) {
        self.config = config
        self.bridge = bridge
        autoWidth = config.width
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
        needsLogin = false
        result = ""
        lastInput = ""
        lastMode = -1
        modeIndex = mode.flatMap { m in config.modes.firstIndex { $0.name == m } } ?? 0
        self.notice = notice ?? config.warnings.first
        input.string = prefill ?? ""
        output.string = ""
        autoWidth = currentInput.isEmpty ? config.width : fittingWidth(currentInput)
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
        } else if needsLogin, isCurrentResult() {
            if resume == nil { startLogin() }
        } else if !currentInput.isEmpty {
            run()
        }
    }

    /// The output belongs to what's in the input box now (same text, same mode).
    private func isCurrentResult() -> Bool {
        currentInput == lastInput && modeIndex == lastMode
    }

    private var currentInput: String { input.string.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Same text, mode and settings as the last result: shows that one, unless `fresh`.
    private func run(fresh: Bool = false) {
        let text = currentInput
        guard !text.isEmpty, config.modes.indices.contains(modeIndex) else { return }
        // Already on screen: only grow, a panel that shrinks under the cursor is distracting.
        autoWidth = max(autoWidth, fittingWidth(text))
        let mode = config.modes[modeIndex]
        if !fresh, let l = last, l.text == text, l.mode == mode.name, l.prompt == mode.prompt,
           l.model == config.model, l.effort == config.effort {
            return showFinished(l)
        }
        cancelRun()
        runId += 1
        activeId = runId
        lastInput = text
        lastMode = modeIndex
        result = ""
        state = .running
        needsLogin = false
        pendingAccept = nil
        notice = nil
        started = Date()
        setOutput("…", color: .tertiaryLabelColor)
        relayout()
        output.scrollToBeginningOfDocument(nil)
        bridge.run(id: runId, system: mode.prompt, text: text)
    }

    private func showFinished(_ l: Finished) {
        cancelRun()
        lastInput = l.text
        lastMode = modeIndex
        result = l.result
        state = .done
        needsLogin = false
        pendingAccept = nil
        notice = nil
        status.stringValue = "上次結果"
        setOutput(result, color: .labelColor)
        relayout()
        output.scrollToBeginningOfDocument(nil)
    }

    /// ↑ in an empty input box: bring back the last text and its result.
    private func recallLast() {
        guard let l = last else { return }
        if let i = config.modes.firstIndex(where: { $0.name == l.mode }) { modeIndex = i }
        input.string = l.text
        input.setSelectedRange(NSRange(location: (l.text as NSString).length, length: 0))
        autoWidth = max(autoWidth, fittingWidth(l.text))
        showFinished(l)
    }

    private func cancelRun() {
        if let id = activeId, state == .running { bridge.cancel(id: id) }
        activeId = nil
    }

    private func accept(copyOnly: Bool) {
        if state == .running, isCurrentResult() {
            pendingAccept = copyOnly
            relayout() // the footer says it's queued
            return
        }
        let text = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard state == .done, !text.isEmpty else { return }
        SystemIO.setClipboard(text)
        let wantPaste = !copyOnly && config.onAccept == "paste"
        if wantPaste && !SystemIO.trusted {
            SystemIO.promptAccessibility()
            notice = "已複製。自動貼上需要 System Settings → Privacy & Security → Accessibility 允許 TextUp"
            autoWidth = max(autoWidth, config.width) // room for the notice
            relayout()
            return
        }
        let source = sourceApp
        hide()
        guard wantPaste else { return }
        source?.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { SystemIO.paste() }
    }

    // MARK: login

    private static let waitingForLogin = "在瀏覽器登入 Claude，完成後會自動翻譯…"

    @objc private func loginClicked() {
        resume == nil ? startLogin() : cancelLogin()
    }

    private func startLogin() {
        guard needsLogin else { return }
        waitForLogin()
        bridge.login { [weak self] ok, message in self?.loginFinished(ok, message) }
    }

    /// Shows that a login is under way, and has it bring back the current text.
    private func waitForLogin() {
        guard config.modes.indices.contains(lastMode) else { return }
        resume = (lastInput, config.modes[lastMode].name, sourceApp)
        setOutput(Self.waitingForLogin, color: .labelColor)
        relayout()
    }

    private func cancelLogin() {
        guard resume != nil else { return }
        resume = nil
        bridge.cancelLogin()
        setOutput("已取消登入", color: .secondaryLabelColor)
        relayout()
    }

    private func loginFinished(_ ok: Bool, _ message: String) {
        guard let r = resume else { return }
        resume = nil
        if ok {
            // Leave the panel alone when it's already in use for something else.
            if !panel.isVisible || needsLogin { show(prefill: r.text, source: r.source, mode: r.mode) }
        } else if panel.isVisible, needsLogin {
            setOutput(message, color: .systemRed)
            relayout()
        }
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
            relayout() // no auto-scroll: long text is read from the top while the rest streams in
        case let .done(id, ms, warm):
            guard id == activeId else { return }
            state = .done
            activeId = nil
            if config.modes.indices.contains(lastMode) {
                let m = config.modes[lastMode]
                last = Finished(text: lastInput, mode: m.name, prompt: m.prompt,
                                model: config.model, effort: config.effort, result: result)
            }
            status.stringValue = "\(shortModel) · \(String(format: "%.2fs", Double(ms) / 1000))\(warm ? "" : " cold")"
            relayout()
            if let copyOnly = pendingAccept {
                pendingAccept = nil
                accept(copyOnly: copyOnly)
            }
        case let .error(id, message, auth):
            guard id == activeId || id == -1 else { return }
            if id == -1 && state != .running {
                notice = message
                autoWidth = max(autoWidth, config.width)
                relayout()
                return
            }
            state = .failed
            activeId = nil
            pendingAccept = nil
            status.stringValue = shortModel
            needsLogin = auth
            if auth, resume != nil { return waitForLogin() } // the login is already open in the browser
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
        case #selector(NSResponder.moveUp(_:)):
            guard textView === input, input.string.isEmpty, last != nil else { return false }
            recallLast()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if needsLogin { cancelLogin() }
            hide()
            return true
        default:
            return false
        }
    }

    func textDidChange(_ notification: Notification) {
        if !isCurrentResult() { pendingAccept = nil } // edited after Enter: don't paste the old text's result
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
        case "r": run(fresh: true); return true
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
        header.onSelect = { [weak self] i in self?.selectMode(i) }
        loginButton.bezelStyle = .rounded
        loginButton.target = self
        loginButton.action = #selector(loginClicked)
        loginButton.refusesFirstResponder = true
        root.addSubview(loginButton)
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
        // Resize the views, not just the container: the container tracks the text view, and a mismatch makes it
        // snap back during layout, which drops the layout and measures as a single line.
        if let scroll = tv.enclosingScrollView, scroll.frame.width != width {
            scroll.setFrameSize(NSSize(width: width, height: scroll.frame.height))
        }
        if tv.frame.width != width { tv.setFrameSize(NSSize(width: width, height: tv.frame.height)) }
        if tc.containerSize.width != width {
            tc.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        }
        lm.ensureLayout(for: tc)
        return max(ceil(lm.usedRect(for: tc).height), ceil(lm.defaultLineHeight(for: font)))
    }

    /// Narrow when the text and its translation should each fit on one line, wide when the input would
    /// overflow its box at the configured width, the configured width otherwise.
    private func fittingWidth(_ text: String) -> CGFloat {
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let cjk = text.unicodeScalars.filter { (0x2E80...0x9FFF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value) }.count
        // Chinese → English comes out roughly 1.6x as wide.
        let growth: CGFloat = cjk * 3 > text.count ? 1.6 : 1
        let widths = text.components(separatedBy: .newlines).map { ($0 as NSString).size(withAttributes: attrs).width }
        let narrow = min(440, config.width)
        if (widths.max() ?? 0) * growth <= narrow - pad * 2 { return narrow }
        let inner = max(config.width - pad * 2, 1)
        let lines = widths.reduce(CGFloat(0)) { $0 + max(1, ceil($1 / inner)) }
        return lines > maxInputLines ? max(860, config.width) : config.width
    }

    private func position() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let vf = screen?.visibleFrame else { return }
        let w = min(userSize?.width ?? autoWidth, vf.width)
        let h = min(userSize?.height ?? panel.frame.height, vf.height)
        // Top sits 20% down the screen, but a tall (user-sized) panel moves up so it stays on screen.
        let y = max(vf.minY, vf.maxY - vf.height * 0.2 - h)
        panel.setFrame(NSRect(x: vf.midX - w / 2, y: y, width: w, height: h), display: false)
    }

    private func relayout() {
        let vf = (panel.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let w = userSize?.width ?? min(autoWidth, vf.width)
        let inner = w - pad * 2
        let lineH = ceil(NSLayoutManager().defaultLineHeight(for: font))
        var y: CGFloat = 12

        header.attributedStringValue = modesLabel()
        if state == .running { status.stringValue = "\(shortModel) · …" }
        if state == .idle { status.stringValue = shortModel }
        let headerW = min(ceil(header.attributedStringValue.size().width) + 6, inner * 0.7)
        header.frame = NSRect(x: pad, y: y, width: headerW, height: 15)
        status.frame = NSRect(x: pad + headerW, y: y, width: inner - headerW, height: 15)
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
            inH = min(inText, lineH * maxInputLines)
        }
        inputScroll.frame = NSRect(x: pad, y: y, width: inner, height: inH)
        y += inH + 12

        separator.isHidden = !showOutput
        outputScroll.isHidden = !showOutput
        loginButton.isHidden = !needsLogin
        loginButton.title = resume == nil ? "登入 Claude" : "取消登入"
        loginButton.sizeToFit()
        let loginH = needsLogin ? loginButton.frame.height + 12 : 0
        if showOutput {
            separator.frame = NSRect(x: pad, y: y, width: inner, height: 1)
            y += 1 + 12
            let outText = textHeight(output, width: inner)
            let outH = userSize.map { max(lineH * 2, $0.height - y - 12 - loginH - footerH) }
                ?? min(outText, max(lineH * 4, vf.height * 0.78 - y - 12 - footerH)) // the top sits 20% down
            outputScroll.frame = NSRect(x: pad, y: y, width: inner, height: outH)
            y += outH + 12
            if needsLogin {
                loginButton.setFrameOrigin(NSPoint(x: pad, y: y))
                y += loginH
            }
        }

        footer.stringValue = footerText()
        footer.textColor = notice != nil ? .systemOrange : pendingAccept != nil ? .labelColor : .tertiaryLabelColor
        footer.frame = NSRect(x: pad, y: y, width: inner, height: 15)
        y += footerH

        let f = panel.frame
        if !panel.inLiveResize {
            // A width change grows both ways, but stays on screen.
            let x = w == f.width ? f.minX : max(vf.minX, min(f.midX - w / 2, vf.maxX - w))
            panel.setFrame(NSRect(x: x, y: f.maxY - y, width: w, height: y), display: true)
        }
        root.frame = NSRect(x: 0, y: 0, width: w, height: y)
    }

    private func modesLabel() -> NSAttributedString {
        let s = NSMutableAttributedString()
        var spans: [ClosedRange<CGFloat>] = []
        for (i, m) in config.modes.enumerated() {
            if i > 0 { s.append(NSAttributedString(string: "   ")) }
            let on = i == modeIndex
            let start = s.size().width
            s.append(NSAttributedString(string: m.name.uppercased(), attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: on ? .bold : .medium),
                .foregroundColor: on ? NSColor.controlAccentColor : NSColor.secondaryLabelColor,
                .kern: 0.6,
            ]))
            spans.append(start - 2...s.size().width + 6) // the label draws 2pt in; a bit of slack around the name
        }
        header.spans = spans
        return s
    }

    private func footerText() -> String {
        if let notice { return notice }
        if let copyOnly = pendingAccept {
            return "完成後自動\(copyOnly || config.onAccept != "paste" ? "複製" : "貼上")…   esc 取消"
        }
        if needsLogin { return resume == nil ? "↵ 登入   ⌘R 重試   esc 關閉" : "esc 取消登入" }
        let accept = config.onAccept == "paste" ? "貼上" : "複製"
        let tab = config.modes.count > 1 ? "   ⇥ 切換模式" : ""
        if state == .done || state == .running, isCurrentResult() {
            return "↵ \(accept)   ⌘↵ 複製\(tab)   ⌘R 重翻   ⌘± 字級   esc 關閉"
        }
        if last != nil, input.string.isEmpty {
            return "⌘V 貼上即翻譯   ↑ 上次結果\(tab)   esc 關閉"
        }
        return "⌘V 貼上即翻譯   ↵ 執行   ⇧↵ 換行\(tab)   esc 關閉"
    }
}
