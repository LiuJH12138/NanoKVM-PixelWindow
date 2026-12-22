import AppKit

/// Compact frosted-glass floating quick bar at the top center of the canvas.
/// Hidden by default during active forwarding unless pinned, paused, or Option-peeked.
@MainActor
final class QuickToolbarView: NSVisualEffectView {
    struct State {
        let dotColor: NSColor
        let metricsText: String
        let capsLock: Bool
        let numLock: Bool
        let magnified: Bool
        let magnificationScale: CGFloat
        let viewOnly: Bool
        let frozen: Bool
        let audioOn: Bool
        let floating: Bool
        let fullScreen: Bool
        let mappingShortTitle: String
        let videoLive: Bool
        let inputReady: Bool
    }

    var onOCR: (() -> Void)?
    var onScreenshotCopy: (() -> Void)?
    var onQuickText: (() -> Void)?
    var onToggleMagnify: (() -> Void)?
    var onToggleViewOnly: (() -> Void)?
    var onToggleFreeze: (() -> Void)?
    var onToggleAudio: (() -> Void)?
    var onToggleFloating: (() -> Void)?
    var onToggleFullScreen: (() -> Void)?
    var onRestoreNative: (() -> Void)?
    var onShowMenu: ((NSView) -> Void)?

    private let dot = NSView()
    private let divider = NSView()
    private var capsLock = false
    private var numLock = false
    private let metricsLabel = NSTextField(labelWithString: "")
    private let capsBadge = NSTextField(labelWithString: "CAPS")
    private let numBadge = NSTextField(labelWithString: "NUM")
    private let ocrButton = NSButton()
    private let shotButton = NSButton()
    private let textButton = NSButton()
    private let zoomButton = NSButton()
    private let viewOnlyButton = NSButton()
    private let freezeButton = NSButton()
    private let audioButton = NSButton()
    private let nativeButton = NSButton()
    private let fullScreenButton = NSButton()
    private let pinButton = NSButton()
    private let moreButton = NSButton()
    private var hoverTracking: NSTrackingArea?
    private(set) var isHovered = false {
        didSet { if oldValue != isHovered { onHoverChanged?(isHovered) } }
    }
    var onHoverChanged: ((Bool) -> Void)?

    init(canvas: NSView) {
        super.init(frame: .zero)
        material = .hudWindow
        state = .active
        blendingMode = .withinWindow
        wantsLayer = true
        layer?.cornerRadius = 15
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        setAccessibilityIdentifier("kvm.quickToolbar")
        canvas.addSubview(self)

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.frame.size = NSSize(width: 8, height: 8)

        metricsLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        metricsLabel.textColor = .labelColor
        metricsLabel.lineBreakMode = .byTruncatingTail
        metricsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        configureBadge(capsBadge, color: .systemOrange, tip: "被控机 Caps Lock 已开启")
        configureBadge(numBadge, color: .systemTeal, tip: "被控机 Num Lock 已开启")

        configureIconButton(ocrButton, symbol: "text.viewfinder", tip: "框选画面 OCR 识字复制（Windows → Mac）", id: "kvm.bar.ocr", action: #selector(tapOCR))
        configureIconButton(shotButton, symbol: "camera", tip: "无损原生截图到剪贴板", id: "kvm.bar.screenshot", action: #selector(tapShot))
        configureIconButton(textButton, symbol: "keyboard", tip: "发送普通文本到 Windows", id: "kvm.bar.text", action: #selector(tapText))
        configureIconButton(zoomButton, symbol: "magnifyingglass", tip: "局部放大镜（也可用 ⌥+滚轮 调节 1×–4×）", id: "kvm.bar.zoom", action: #selector(tapZoom))
        configureIconButton(viewOnlyButton, symbol: "eye", tip: "仅查看模式（锁定键鼠防误触）", id: "kvm.bar.viewOnly", action: #selector(tapViewOnly))
        configureIconButton(freezeButton, symbol: "snowflake", tip: "冻结 / 恢复当前画面", id: "kvm.bar.freeze", action: #selector(tapFreeze))
        configureIconButton(audioButton, symbol: "speaker.slash", tip: "开关 HDMI 音频监听", id: "kvm.bar.audio", action: #selector(tapAudio))
        configureIconButton(nativeButton, symbol: "1.square", tip: "恢复 1:1 原生像素大小", id: "kvm.bar.native", action: #selector(tapNative))
        configureIconButton(fullScreenButton, symbol: "arrow.up.left.and.arrow.down.right", tip: "切换全屏显示", id: "kvm.bar.fullscreen", action: #selector(tapFullScreen))
        configureIconButton(pinButton, symbol: "pin", tip: "窗口置顶", id: "kvm.bar.pin", action: #selector(tapPin))
        configureIconButton(moreButton, symbol: "ellipsis.circle", tip: "控制与设置菜单（也可用 ⌥+右键 随时呼出）", id: "kvm.bar.more", action: #selector(tapMore))

        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.2).cgColor
        for view in [dot, metricsLabel, capsBadge, numBadge, divider, moreButton] { addSubview(view) }
        for button in shortcuts { addSubview(button, positioned: .below, relativeTo: moreButton) }
        fitToCanvas()
    }

    private var shortcuts: [NSButton] {
        [ocrButton, shotButton, textButton, zoomButton, viewOnlyButton, freezeButton,
         audioButton, nativeButton, fullScreenButton, pinButton]
    }

    // Reserve More first. Only whole buttons and whole labels are admitted.
    func fitToCanvas() {
        guard let canvas = superview else { return }
        let available = max(0, canvas.bounds.width - 20)
        var x: CGFloat = 10
        func place(_ view: NSView, _ width: CGFloat, _ height: CGFloat) {
            view.frame = NSRect(x: x, y: floor((30 - height) / 2), width: width, height: height)
            view.isHidden = false
            x += width + 4
        }
        place(dot, 8, 8)
        let buttons = shortcuts
        let remaining = available - x - 32 // More and trailing padding
        let count = max(0, min(buttons.count, Int(remaining / 28)))
        var extra = remaining - CGFloat(count) * 28
        for (label, enabled) in [(metricsLabel, true), (capsBadge, capsLock), (numBadge, numLock)] {
            let width = max(34, ceil(label.intrinsicContentSize.width))
            label.isHidden = !enabled || extra < width + 4
            if !label.isHidden {
                place(label, width, 14)
                extra -= width + 4
            }
        }
        divider.isHidden = extra < 5
        if !divider.isHidden { place(divider, 1, 14) }
        for (index, button) in buttons.enumerated() {
            button.isHidden = index >= count
            if !button.isHidden { place(button, 24, 22) }
        }
        place(moreButton, 24, 22)
        let width = x + 4
        frame = NSRect(x: floor(canvas.bounds.midX - width / 2), y: canvas.bounds.maxY - 40,
                       width: width, height: 30)
    }

    required init?(coder: NSCoder) { nil }

    private func configureBadge(_ label: NSTextField, color: NSColor, tip: String) {
        label.font = .systemFont(ofSize: 9, weight: .bold)
        label.textColor = .white
        label.backgroundColor = color.withAlphaComponent(0.88)
        label.drawsBackground = true
        label.isBezeled = false
        label.alignment = .center
        label.wantsLayer = true
        label.layer?.cornerRadius = 4
        label.layer?.masksToBounds = true
        label.toolTip = tip
        label.isHidden = true
    }

    private func configureIconButton(_ button: NSButton, symbol: String, tip: String, id: String, action: Selector) {
        button.bezelStyle = .texturedRounded
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        button.imageScaling = .scaleProportionallyDown
        button.contentTintColor = .labelColor
        button.toolTip = tip
        button.refusesFirstResponder = true
        button.target = self
        button.action = action
        button.setAccessibilityIdentifier(id)
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
    }

    func update(_ value: State) {
        dot.layer?.backgroundColor = value.dotColor.cgColor
        metricsLabel.stringValue = value.metricsText
        capsLock = value.capsLock
        numLock = value.numLock
        fitToCanvas()

        ocrButton.isEnabled = value.videoLive
        shotButton.isEnabled = value.videoLive
        freezeButton.isEnabled = value.videoLive || value.frozen
        textButton.isEnabled = value.videoLive

        applyToggleStyle(zoomButton, active: value.magnified, symbol: value.magnified ? "minus.magnifyingglass" : "magnifyingglass",
                         tint: .systemYellow)
        zoomButton.toolTip = value.magnified
            ? String(format: "退出局部放大（当前 %.1f×）", value.magnificationScale)
            : "局部放大镜（也可用 ⌥+滚轮 调节 1×–4×）"

        applyToggleStyle(viewOnlyButton, active: value.viewOnly, symbol: value.viewOnly ? "lock.fill" : "eye",
                         tint: .systemBlue)
        viewOnlyButton.toolTip = value.viewOnly ? "退出仅查看模式（恢复键鼠转发）" : "仅查看模式（锁定键鼠防误触）"

        applyToggleStyle(freezeButton, active: value.frozen, symbol: "snowflake", tint: .systemOrange)
        freezeButton.toolTip = value.frozen ? "恢复实时画面" : "冻结当前画面"

        applyToggleStyle(audioButton, active: value.audioOn, symbol: value.audioOn ? "speaker.wave.2.fill" : "speaker.slash",
                         tint: .systemGreen)

        applyToggleStyle(fullScreenButton, active: value.fullScreen,
                         symbol: value.fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                         tint: .systemIndigo)

        applyToggleStyle(pinButton, active: value.floating, symbol: value.floating ? "pin.fill" : "pin",
                         tint: .systemPink)
        pinButton.isEnabled = !value.fullScreen
        nativeButton.isEnabled = !value.fullScreen
    }

    private func applyToggleStyle(_ button: NSButton, active: Bool, symbol: String, tint: NSColor) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: button.toolTip)
        button.contentTintColor = active ? tint : .labelColor
        button.layer?.backgroundColor = active ? tint.withAlphaComponent(0.22).cgColor : NSColor.clear.cgColor
    }

    func setVisible(_ visible: Bool, animated: Bool = true) {
        let targetAlpha: CGFloat = visible ? 1 : 0
        if !visible && isHidden { return }
        if visible && !isHidden && alphaValue == 1 { return }
        if visible { isHidden = false }
        guard animated else {
            alphaValue = targetAlpha
            isHidden = !visible
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = visible ? 0.14 : 0.20
            animator().alphaValue = targetAlpha
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.alphaValue < 0.05 { self.isHidden = true }
            }
        })
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self, userInfo: nil)
        hoverTracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}

    @objc private func tapOCR() { onOCR?() }
    @objc private func tapShot() { onScreenshotCopy?() }
    @objc private func tapText() { onQuickText?() }
    @objc private func tapZoom() { onToggleMagnify?() }
    @objc private func tapViewOnly() { onToggleViewOnly?() }
    @objc private func tapFreeze() { onToggleFreeze?() }
    @objc private func tapAudio() { onToggleAudio?() }
    @objc private func tapNative() { onRestoreNative?() }
    @objc private func tapFullScreen() { onToggleFullScreen?() }
    @objc private func tapPin() { onToggleFloating?() }
    @objc private func tapMore() { onShowMenu?(moreButton) }
}

/// Bottom-center non-blocking pill toast for crisp visual confirmation.
@MainActor
final class ToastBanner: NSVisualEffectView {
    private let label = NSTextField(labelWithString: "")
    private let actionButton = NSButton(title: "", target: nil, action: nil)
    private let copyButton = NSButton(title: "复制结果", target: nil, action: nil)
    private var hideWork: DispatchWorkItem?
    private var actionHandler: (() -> Void)?
    private var copyHandler: (() -> Void)?
    weak var badge: MagnifyBadgeView?

    init(canvas: NSView) {
        super.init(frame: .zero)
        material = .hudWindow
        state = .active
        blendingMode = .withinWindow
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        isHidden = true
        setAccessibilityIdentifier("kvm.toast")
        canvas.addSubview(self)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        for button in [copyButton, actionButton] {
            button.controlSize = .small
            button.isBordered = false
            button.contentTintColor = .controlAccentColor
            button.refusesFirstResponder = true
            button.target = self
            button.action = #selector(triggerAction(_:))
            button.isHidden = true
            addSubview(button)
        }
    }

    required init?(coder: NSCoder) { nil }

    func fitToCanvas() {
        guard let canvas = superview, !isHidden else { return }
        let actions = [copyButton, actionButton].filter { !$0.isHidden }
        let buttonWidth: CGFloat = actions.count == 2 ? 58 : 100
        let controls = CGFloat(actions.count) * buttonWidth
        let width = min(canvas.bounds.width - 16, max(controls, ceil(label.intrinsicContentSize.width)) + 20)
        let compact = canvas.bounds.height < 120
        let height: CGFloat = actions.isEmpty ? 30 : (compact ? 38 : 50)
        frame = NSRect(x: floor(canvas.bounds.midX - width / 2), y: compact ? 2 : 8, width: width, height: height)
        label.frame = NSRect(x: 10, y: actions.isEmpty ? 7 : height - (compact ? 18 : 23), width: width - 20, height: 17)
        label.alignment = .center
        for (index, button) in actions.enumerated() {
            button.frame = NSRect(x: (width - controls) / 2 + CGFloat(index) * buttonWidth, y: compact ? 0 : 3,
                                  width: buttonWidth, height: 20)
        }
    }

    private var hasActiveAction: Bool {
        !isHidden && (!actionButton.isHidden || !copyButton.isHidden)
    }

    func showOCRResult(_ message: String, view: @escaping () -> Void, copy: @escaping () -> Void) {
        show(message, duration: 10, actionTitle: "查看全文", action: view)
        copyHandler = copy
        copyButton.isHidden = false
        fitToCanvas()
    }

    func show(_ text: String, duration: TimeInterval = 2.0, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        let incomingHasAction = actionTitle != nil && action != nil
        // Never let a transient status toast silently discard an actionable OCR/copy toast.
        if !incomingHasAction && hasActiveAction { return }
        hideWork?.cancel()
        label.stringValue = text
        label.toolTip = text
        actionButton.title = actionTitle ?? ""
        actionButton.isHidden = actionTitle == nil || action == nil
        actionHandler = action
        copyButton.isHidden = true
        copyHandler = nil
        badge?.suppressed = true
        isHidden = false
        fitToCanvas()
        let work = DispatchWorkItem { [weak self] in self?.dismiss() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.8, duration), execute: work)
    }

    func dismiss() {
        hideWork?.cancel()
        hideWork = nil
        actionHandler = nil
        copyHandler = nil
        label.stringValue = ""
        label.toolTip = nil
        isHidden = true
        badge?.suppressed = false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let hit = super.hitTest(point) else { return nil }
        return hit is NSButton ? hit : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseDragged(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func otherMouseDragged(with event: NSEvent) {}
    override func otherMouseUp(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}

    @objc private func triggerAction(_ sender: NSButton) {
        let handler = sender === copyButton ? copyHandler : actionHandler
        dismiss()
        handler?()
    }
}

/// Compact bottom-right pill shown while local magnification is active.
@MainActor
final class MagnifyBadgeView: NSVisualEffectView {
    private let button = NSButton(title: "", target: nil, action: nil)
    var onReset: (() -> Void)?
    private var magnified = false
    var suppressed = false { didSet { isHidden = suppressed || !magnified } }

    init(canvas: NSView) {
        super.init(frame: .zero)
        material = .hudWindow
        state = .active
        blendingMode = .withinWindow
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.systemYellow.withAlphaComponent(0.45).cgColor
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        canvas.addSubview(self)

        button.isBordered = false
        button.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        button.contentTintColor = .systemYellow
        button.refusesFirstResponder = true
        button.target = self
        button.action = #selector(tapReset)
        button.toolTip = "点击退出局部放大（⌥+滚轮调节倍率，⌥+右键拖动平移画面）"
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)

        NSLayoutConstraint.activate([
            trailingAnchor.constraint(equalTo: canvas.trailingAnchor, constant: -10),
            bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -10),
            button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            button.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            button.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func update(scale: CGFloat) {
        magnified = scale > 1.01
        button.title = String(format: "%.1f× 放大 · 点击复位", scale)
        isHidden = suppressed || !magnified
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    @objc private func tapReset() { onReset?() }
}

/// Unified quick-send text & password sheet supporting both direct ASCII typing and USB transfer.
@MainActor
final class QuickSendTextPanel: NSPanel, NSTextViewDelegate, NSTextFieldDelegate {
    enum Mode { case text, password }

    enum Action {
        case typeASCII(text: String, allowMultiline: Bool, isSecret: Bool)
        case sendViaUSB(text: String, legacyCRLFWithBOM: Bool)
        case cancelled
    }

    private let summaryLabel = NSTextField(labelWithString: "")
    private let scrollView = NSScrollView()
    private let textView = NSTextView()
    private let secureField = NSSecureTextField()
    private let passwordToggle = NSButton(checkboxWithTitle: "发送密码（掩码直输）", target: nil, action: nil)
    private let multilineToggle = NSButton(checkboxWithTitle: "允许键入换行与 Tab（Enter / Tab 键）", target: nil, action: nil)
    private let legacyBOMToggle = NSButton(checkboxWithTitle: "兼容旧版记事本（U 盘导出用 CRLF + BOM）", target: nil, action: nil)
    private let pasteClipboardButton = NSButton(title: "填入剪贴板", target: nil, action: nil)
    private let usbButton = NSButton(title: "经中转 U 盘发送", target: nil, action: nil)
    private let typeButton = NSButton(title: "逐字键入到 Windows", target: nil, action: nil)
    private let cancelButton = NSButton(title: "取消", target: nil, action: nil)

    private let canTypeDirect: Bool
    private let canSendUSB: Bool
    private var completion: ((Action) -> Void)?
    private var confirmedEnterCount = 0
    private var confirmedTabCount = 0

    private var isPassword: Bool { passwordToggle.state == .on }

    init(mode: Mode = .text, initialText: String = "", canTypeDirect: Bool, canSendUSB: Bool, onFinish: @escaping (Action) -> Void) {
        self.canTypeDirect = canTypeDirect
        self.canSendUSB = canSendUSB
        self.completion = onFinish
        super.init(contentRect: NSRect(x: 0, y: 0, width: 540, height: 340), styleMask: [.titled],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false

        guard let content = contentView else { return }

        summaryLabel.frame = NSRect(x: 20, y: 302, width: 390, height: 20)
        summaryLabel.font = .systemFont(ofSize: 12, weight: .medium)
        summaryLabel.textColor = .secondaryLabelColor
        content.addSubview(summaryLabel)

        pasteClipboardButton.frame = NSRect(x: 424, y: 298, width: 96, height: 26)
        pasteClipboardButton.bezelStyle = .rounded
        pasteClipboardButton.controlSize = .small
        pasteClipboardButton.target = self
        pasteClipboardButton.action = #selector(loadClipboard)
        content.addSubview(pasteClipboardButton)

        scrollView.frame = NSRect(x: 20, y: 126, width: 500, height: 164)
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        textView.frame = NSRect(x: 0, y: 0, width: 496, height: 160)
        textView.isEditable = true
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        textView.allowsUndo = false
        textView.string = mode == .text ? initialText : ""
        textView.delegate = self
        scrollView.documentView = textView
        content.addSubview(scrollView)

        secureField.frame = NSRect(x: 20, y: 256, width: 500, height: 28)
        secureField.placeholderString = "输入密码（仅单行 ASCII，确认后直接逐字键入，不写入剪贴板或磁盘）"
        secureField.cell?.usesSingleLineMode = false
        secureField.isHidden = mode != .password
        secureField.delegate = self
        content.addSubview(secureField)

        passwordToggle.frame = NSRect(x: 20, y: 98, width: 240, height: 20)
        passwordToggle.target = self
        passwordToggle.action = #selector(modeChanged)
        content.addSubview(passwordToggle)

        multilineToggle.frame = NSRect(x: 270, y: 98, width: 250, height: 20)
        multilineToggle.target = self
        multilineToggle.action = #selector(multilineToggled)
        content.addSubview(multilineToggle)

        legacyBOMToggle.frame = NSRect(x: 20, y: 72, width: 460, height: 20)
        content.addSubview(legacyBOMToggle)

        let hint = NSTextField(labelWithString: "提示：逐字键入前请确认被控机为英文输入法；键入途中可按 Esc 立即取消。")
        hint.frame = NSRect(x: 20, y: 48, width: 500, height: 16)
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        content.addSubview(hint)

        cancelButton.frame = NSRect(x: 20, y: 12, width: 84, height: 28)
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelSheet)
        content.addSubview(cancelButton)

        usbButton.frame = NSRect(x: 222, y: 12, width: 136, height: 28)
        usbButton.bezelStyle = .rounded
        usbButton.target = self
        usbButton.action = #selector(sendUSB)
        content.addSubview(usbButton)

        typeButton.frame = NSRect(x: 366, y: 12, width: 154, height: 28)
        typeButton.bezelStyle = .rounded
        typeButton.target = self
        typeButton.action = #selector(sendType)
        content.addSubview(typeButton)

        passwordToggle.state = mode == .password ? .on : .off
        configureMode()
        refreshState()
    }

    private var currentText: String {
        isPassword ? (secureField.currentEditor()?.string ?? secureField.stringValue) : textView.string
    }

    func textDidChange(_ notification: Notification) {
        if multilineToggle.state == .on {
            let summary = TextTyper.summarize(textView.string)
            if summary.enterCount != confirmedEnterCount || summary.tabCount != confirmedTabCount {
                multilineToggle.state = .off
            }
        }
        refreshState()
    }
    func controlTextDidChange(_ obj: Notification) {
        if isPassword && TextTyper.validate(currentText) != nil { rejectPassword() }
        else { refreshState() }
    }

    @objc private func multilineToggled() {
        if multilineToggle.state == .on {
            let summary = TextTyper.summarize(textView.string)
            confirmedEnterCount = summary.enterCount
            confirmedTabCount = summary.tabCount
        }
        refreshState()
    }

    private func clearPassword() {
        secureField.currentEditor()?.string = ""
        _ = secureField.abortEditing()
        secureField.stringValue = ""
    }

    private func configureMode() {
        title = isPassword ? "发送密码（掩码直输）" : "发送普通文本到 Windows"
        setAccessibilityIdentifier(isPassword ? "kvm.quickSendPassword" : "kvm.quickSendText")
        scrollView.isHidden = isPassword
        secureField.isHidden = !isPassword
        pasteClipboardButton.isHidden = isPassword
        multilineToggle.isHidden = isPassword
        multilineToggle.state = .off
        legacyBOMToggle.isHidden = isPassword
        usbButton.isHidden = isPassword
        initialFirstResponder = isPassword ? secureField : textView
    }

    @objc private func modeChanged() {
        clearPassword()
        textView.string = ""
        configureMode()
        makeFirstResponder(initialFirstResponder)
        refreshState()
    }

    private func rejectPassword() {
        clearPassword()
        refreshState()
        summaryLabel.stringValue = "已拒绝输入，密码仅允许单行可打印 ASCII，不能含换行或 Tab"
        makeFirstResponder(secureField)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isPassword, event.type == .keyDown, event.keyCode == 9,
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command {
            NSSound.beep()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc private func loadClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        fill(text)
    }

    func fill(_ text: String) {
        if isPassword {
            guard TextTyper.validate(text) == nil else { rejectPassword(); return }
            clearPassword()
            secureField.stringValue = text
            makeFirstResponder(secureField)
        } else {
            textView.string = text
            // Require explicit re-confirmation whenever content changes to prevent accidental Enter/Tab execution.
            multilineToggle.state = .off
        }
        refreshState()
    }

    @objc private func refreshState() {
        let text = currentText
        let summary = TextTyper.summarize(text)
        let allowMultiline = multilineToggle.state == .on && passwordToggle.state == .off
        let needsMultilineConfirm = summary.enterCount > 0 || summary.tabCount > 0
        let typingAllowed = !text.isEmpty && canTypeDirect &&
            (allowMultiline ? summary.isMultilineASCII : summary.isSingleLineASCII)
        let usbAllowed = !text.isEmpty && canSendUSB && passwordToggle.state == .off

        typeButton.isEnabled = typingAllowed
        usbButton.isEnabled = usbAllowed
        // In multiline NSTextView mode, keep bare Return for inserting newlines; use Cmd+Return for safe submit.
        // Password single-line NSSecureTextField keeps bare Return for direct typing.
        if isPassword {
            typeButton.keyEquivalent = typingAllowed ? "\r" : ""
            typeButton.keyEquivalentModifierMask = []
            usbButton.keyEquivalent = ""
            usbButton.keyEquivalentModifierMask = []
        } else {
            let safeDefaultType = typingAllowed && !needsMultilineConfirm
            typeButton.keyEquivalent = safeDefaultType ? "\r" : ""
            typeButton.keyEquivalentModifierMask = safeDefaultType ? [.command] : []
            let safeDefaultUSB = !safeDefaultType && usbAllowed && !typingAllowed
            usbButton.keyEquivalent = safeDefaultUSB ? "\r" : ""
            usbButton.keyEquivalentModifierMask = safeDefaultUSB ? [.command] : []
        }

        if isPassword {
            summaryLabel.stringValue = canTypeDirect ? "仅限单行可打印 ASCII，密码不会导出到 U 盘" : "键鼠尚未就绪，无法发送密码"
        } else if text.isEmpty {
            summaryLabel.stringValue = "请输入或填入剪贴板文本"
        } else if summary.containsNonASCII {
            summaryLabel.stringValue = "\(summary.characterCount) 字 · \(summary.lineCount) 行 · 含中文/非 ASCII（推荐走中转 U 盘）"
        } else if summary.isSingleLineASCII {
            summaryLabel.stringValue = "\(summary.characterCount) 字符 · 纯单行 ASCII（可直接逐字键入）"
        } else if summary.isMultilineASCII {
            var specials: [String] = []
            if summary.enterCount > 0 { specials.append("\(summary.enterCount) 次 Enter") }
            if summary.tabCount > 0 { specials.append("\(summary.tabCount) 次 Tab") }
            let detail = specials.joined(separator: "、")
            let hint = allowMultiline ? "将发送 \(detail)，请点击按钮确认" : "含 \(detail)（勾选右侧可逐字键入）"
            summaryLabel.stringValue = "\(summary.characterCount) 字符 · \(summary.lineCount) 行 · \(hint)"
        } else {
            summaryLabel.stringValue = "\(summary.characterCount) 字符 · 含控制字符（建议走中转 U 盘）"
        }
    }

    private func finish(_ action: Action) {
        let callback = completion
        completion = nil
        clearPassword()
        sheetParent?.endSheet(self)
        orderOut(nil)
        callback?(action)
    }

    override func orderOut(_ sender: Any?) {
        clearPassword()
        super.orderOut(sender)
    }

    override func close() {
        if completion != nil { finish(.cancelled) }
        super.close()
    }

    override func cancelOperation(_ sender: Any?) { cancelSheet() }

    @objc private func cancelSheet() { finish(.cancelled) }
    @objc private func sendUSB() {
        guard !isPassword, canSendUSB, !textView.string.isEmpty else { return }
        finish(.sendViaUSB(text: textView.string, legacyCRLFWithBOM: legacyBOMToggle.state == .on))
    }
    @objc private func sendType() {
        let allowMultiline = multilineToggle.state == .on && passwordToggle.state == .off
        let text = currentText
        guard canTypeDirect, !text.isEmpty, TextTyper.validate(text, allowMultiline: allowMultiline) == nil else {
            if isPassword { rejectPassword() }
            return
        }
        finish(.typeASCII(text: text, allowMultiline: allowMultiline, isSecret: isPassword))
    }
}
