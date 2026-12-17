import AppKit

/// A saved serial path alone is never evidence of which screen it controls.
struct VideoSerialPairing {
    static let defaultsKey = "KVMVideoSerialPairs"
    private(set) var saved: [String: String]
    private(set) var confirmedVideoUniqueID: String?
    private(set) var confirmedSerialPath: String?

    struct Choice {
        let videoID: String
        let generation: UInt64
        let path: String

        init?(video: CaptureSnapshot, path: String) {
            guard video.isLive, let id = video.activeDeviceUniqueID, !id.isEmpty, !path.isEmpty else { return nil }
            videoID = id
            generation = video.generation
            self.path = path
        }
    }

    mutating func observe(_ video: CaptureSnapshot) {
        guard let id = video.activeDeviceUniqueID, !id.isEmpty else { return }
        if let path = saved[id], !path.isEmpty {
            confirmedVideoUniqueID = id
            confirmedSerialPath = path
        } else {
            confirmedVideoUniqueID = nil
            confirmedSerialPath = nil
        }
    }

    mutating func confirm(_ choice: Choice, for video: CaptureSnapshot) -> Bool {
        guard video.isLive, choice.videoID == video.activeDeviceUniqueID,
              choice.generation == video.generation else { return false }
        saved[choice.videoID] = choice.path
        observe(video)
        return true
    }

    func path(for video: CaptureSnapshot) -> String? {
        guard video.isLive, let id = video.activeDeviceUniqueID, id == confirmedVideoUniqueID else { return nil }
        return confirmedSerialPath
    }

    func matches(_ video: CaptureSnapshot, activePath: String?) -> Bool {
        guard let activePath else { return false }
        return path(for: video) == activePath
    }

    func connect(_ video: CaptureSnapshot, signal: CaptureLiveSignal, serial: KVMSerial, force: Bool = false) {
        guard let path = path(for: video) else { return }
        signal.whileLive(video) {
            serial.setVideoLive(true)
            serial.setAutoConnectEnabled(true)
            if force { serial.select(path) }
            else { serial.connect(path: path) }
        }
    }
}

/// Only actual buttons are interactive. The rest of the HUD owns its entire click,
/// even if focusing the canvas causes it to disappear before mouse-up.
private final class StatusHUD: NSVisualEffectView {
    private let video = NSTextField(labelWithString: "")
    private let input = NSTextField(labelWithString: "")
    private let retryVideo = NSButton(title: "重连画面", target: nil, action: nil)
    private let retryInput = NSButton(title: "重连键鼠", target: nil, action: nil)
    private let cancel = NSButton(title: "取消", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private let actions = NSStackView()
    var focusCanvas: (() -> Void)?

    init(canvas: PixelView, controller: Controller) {
        super.init(frame: .zero)
        material = .hudWindow
        state = .active
        blendingMode = .withinWindow
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        canvas.addSubview(self)

        for (label, id) in [(video, "kvm.videoStatus"), (input, "kvm.inputStatus")] {
            label.setAccessibilityIdentifier(id)
            label.font = .systemFont(ofSize: 12)
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        progress.style = .bar
        progress.isIndeterminate = false
        progress.controlSize = .small
        progress.setAccessibilityIdentifier("kvm.typingProgress")
        actions.spacing = 5
        actions.addArrangedSubview(progress)
        for (button, id, action) in [
            (retryVideo, "kvm.reconnectVideo", #selector(Controller.reconnectVideo)),
            (retryInput, "kvm.reconnectInput", #selector(Controller.reconnectInput)),
            (cancel, "kvm.cancelTyping", #selector(Controller.cancelTyping))
        ] {
            button.setAccessibilityIdentifier(id)
            button.target = controller
            button.action = action
            button.refusesFirstResponder = true
            button.controlSize = .small
            button.toolTip = button === cancel ? "取消逐字键入（Esc）" : button.title
            actions.addArrangedSubview(button)
        }

        let stack = NSStackView(views: [video, input, actions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 10),
            topAnchor.constraint(equalTo: canvas.topAnchor, constant: 10),
            trailingAnchor.constraint(lessThanOrEqualTo: canvas.trailingAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            progress.widthAnchor.constraint(greaterThanOrEqualToConstant: 65)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func display(videoLine: String, inputLine: String, retryCapture: Bool, retrySerial: Bool,
                 typing: TextTypingProgress?, forwarding: Bool) {
        isHidden = forwarding
        video.stringValue = videoLine
        video.toolTip = videoLine
        input.stringValue = inputLine
        input.toolTip = inputLine
        toolTip = videoLine + "\n" + inputLine
        retryVideo.isHidden = !retryCapture
        retryInput.isHidden = !retrySerial
        cancel.isHidden = typing == nil
        progress.isHidden = typing == nil
        actions.isHidden = !retryCapture && !retrySerial && typing == nil
        if let typing {
            progress.maxValue = Double(typing.totalCount)
            progress.doubleValue = Double(typing.confirmedCount)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit is NSButton ? hit : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { focusCanvas?() }
    override func rightMouseDown(with event: NSEvent) { focusCanvas?() }
    override func otherMouseDown(with event: NSEvent) { focusCanvas?() }
    override func scrollWheel(with event: NSEvent) {}
}

/// One instance per .terminateLater. Withdrawing the USB request can call its
/// decision handler synchronously, so consume the reply before withdrawing.
@MainActor
final class TerminationAttempt {
    enum Outcome { case cancelled, timedOut, terminated }
    private var reply: ((Outcome) -> Void)?
    private var transferPending = true
    private var deadline: DispatchWorkItem?
    var withdraw: (@MainActor () -> Void)?
    var transferInProgress: () -> Bool = { true }

    init(reply: @escaping (Outcome) -> Void) { self.reply = reply }

    func waitForIO(seconds: TimeInterval = 5) {
        guard reply != nil, transferPending, withdraw != nil, deadline == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.transferPending, self.transferInProgress() else { return }
            self.finish(.timedOut)
        }
        deadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func transferResolved(_ allow: Bool) -> Bool {
        guard reply != nil, transferPending else { return false }
        transferPending = false
        deadline?.cancel()
        withdraw = nil
        if !allow { finish(.cancelled) }
        return allow
    }

    func serialClosed() { finish(.terminated) }

    private func finish(_ outcome: Outcome) {
        guard let reply else { return }
        self.reply = nil
        deadline?.cancel()
        if outcome == .timedOut { withdraw?() }
        withdraw = nil
        reply(outcome)
    }
}

@MainActor
final class Controller: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let capture = Capture()
    private let serial = KVMSerial()
    private let controls = NSMenu(title: "控制")
    private let defaults = UserDefaults.standard
    private lazy var pairing = VideoSerialPairing(saved: defaults.dictionary(forKey: VideoSerialPairing.defaultsKey)
                                                   as? [String: String] ?? [:])
    private var window: PixelWindow?
    private var canvas: PixelView?
    private var transfer: USBTransfer?
    private var hud: StatusHUD?
    private var focusObservation: NSKeyValueObservation?
    private var trackingMenus = Set<ObjectIdentifier>()
    private var deviceMenu: NSMenu?
    private var portMenu: NSMenu?
    private var menuVideoStatus: NSMenuItem?
    private var menuInputStatus: NSMenuItem?
    private var sheetOpening = false
    private var termination: TerminationAttempt?
    private var exitPending: Bool { termination != nil }
    private var shuttingDown = false
    private var manuallyDisconnected = false
    private var switchingVideo = false
    private var targetSession: UInt64 = 0
    private var typing: TextTypingProgress?
    private var cancelling = false
    private var pixels = CGSize(width: 1920, height: 1080)
    private var zoom: CGFloat = 1
    private var video = CaptureSnapshot(state: .waitingForPermission, generation: 0,
                                        activeDeviceUniqueID: nil, message: "正在等待画面…")
    private lazy var keyboard = serial.snapshot

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let appMenu = NSMenu()
        menu.addItem(withTitle: "NanoKVM", action: nil, keyEquivalent: "").submenu = appMenu
        for (title, key) in [("关闭窗口并退出", "w"), ("退出 NanoKVM 原生窗口", "q")] {
            appMenu.addItem(withTitle: title, action: #selector(NSApplication.terminate(_:)), keyEquivalent: key).target = NSApp
        }
        menu.addItem(withTitle: controls.title, action: nil, keyEquivalent: "").submenu = controls
        controls.delegate = self
        controls.autoenablesItems = false
        NSApp.mainMenu = menu

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(screensChanged(_:)),
                           name: NSApplication.didChangeScreenParametersNotification, object: nil)
        center.addObserver(self, selector: #selector(menuBegan(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(menuEnded(_:)), name: NSMenu.didEndTrackingNotification, object: nil)
        createWindowIfPossible()
    }

    private func createWindowIfPossible() {
        let screens = NSScreen.screens
        guard window == nil, !exitPending, !screens.isEmpty else { return }
        let saved = defaults.string(forKey: "frame").map(NSRectFromString)
        let center = saved.flatMap { $0.isEmpty ? nil : NSPoint(x: $0.midX, y: $0.midY) }
        let previous = center.flatMap { point in screens.first { $0.frame.contains(point) } }
        guard let screen = previous ?? screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? screens.first
        else { return }
        let area = screen.visibleFrame
        let origin = NSPoint(x: area.midX, y: area.midY)
        let savedZoom = defaults.double(forKey: "zoom")
        if savedZoom.isFinite && savedZoom > 0 { zoom = CGFloat(savedZoom) }
        let frame = fittedFrame(pixels: pixels, zoom: zoom, area: area, scale: screen.backingScaleFactor,
                                center: previous == nil ? origin : (center ?? origin))
        let window = PixelWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        self.window = window
        window.title = "NanoKVM 原生窗口"
        window.isOpaque = true
        window.hasShadow = false
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        applyWindowOptions()

        let canvas = PixelView(session: capture.session, serial: serial)
        self.canvas = canvas
        transfer = USBTransfer(window: window)
        canvas.resizeLocked = defaults.bool(forKey: "resizeLocked")
        canvas.allowsBackgroundInput = defaults.bool(forKey: "backgroundControl")
        canvas.onPasteText = { [weak self] text in self?.transfer?.offerClipboard(text) }
        canvas.canDropFiles = { [weak self] in
            guard let self else { return false }
            return self.transfer?.canDrop == true && self.typing == nil && !self.exitPending
        }
        canvas.onDropFiles = { [weak self] urls in self?.transfer?.accept(urls) == true }
        canvas.onResize = { [weak self] width in
            guard let self, let window = self.window else { return }
            self.zoom = width * window.backingScaleFactor / self.pixels.width
            self.saveFrame()
        }
        canvas.onAdjustmentChanged = { [weak self] in self?.refresh() }
        canvas.onRestore = { [weak self] in self?.restoreNativeSize() }
        canvas.onCancelTyping = { [weak self] in self?.cancelTyping() }
        canvas.onActivate = { [weak self] in self?.focusCanvas() }
        window.contentView = canvas
        window.delegate = self
        let hud = StatusHUD(canvas: canvas, controller: self)
        hud.focusCanvas = { [weak self] in
            guard let self else { return }
            if self.keyboard.lastInputWarning != nil { self.serial.clearInputWarning() }
            self.focusCanvas()
        }
        self.hud = hud
        focusObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refresh() }
        }

        serial.onSnapshot = { [weak self] snapshot in
            guard let self, !self.shuttingDown else { return }
            let old = self.keyboard
            self.keyboard = snapshot
            // Replugging Target USB does not change the serial port generation.
            if old.targetAttached && !snapshot.targetAttached { self.targetSession &+= 1 }
            // Do not relayout, announce AX changes or reset held input for each ACK.
            if old.phase != snapshot.phase || old.targetAttached != snapshot.targetAttached ||
                old.error != snapshot.error || old.lastInputWarning != snapshot.lastInputWarning ||
                old.selectedPath != snapshot.selectedPath || old.activePath != snapshot.activePath ||
                old.generation != snapshot.generation {
                self.refresh()
            }
        }
        capture.onLiveChanged = { [weak serial] live in
            // This callback runs on captureQueue, even if AppKit is busy.
            // Only the paired main-queue snapshot below may grant access.
            if !live { serial?.setVideoLive(false) }
        }
        capture.onSize = { [weak self] size in
            guard let self, !self.shuttingDown else { return }
            self.pixels = size
            self.canvas?.aspect = size.width / size.height
            self.fit()
        }
        capture.onSnapshot = { [weak self] snapshot in
            guard let self, !self.shuttingDown else { return }
            if self.switchingVideo && snapshot.generation == self.video.generation { return }
            self.switchingVideo = false
            let changed = snapshot.activeDeviceUniqueID != self.video.activeDeviceUniqueID ||
                          snapshot.generation != self.video.generation
            let becameLive = snapshot.isLive && (changed || !self.video.isLive)
            self.video = snapshot
            self.pairing.observe(snapshot)
            if becameLive { self.connectPairedInput() }
            self.refresh()
        }
        focusCanvas()
        refresh()
        serial.startHotplugMonitor()
        capture.start()
    }

    private func connectPairedInput(force: Bool = false) {
        guard !manuallyDisconnected, !switchingVideo, !shuttingDown else { return }
        pairing.connect(video, signal: capture.liveSignal, serial: serial, force: force)
    }

    private func focusCanvas() {
        guard let window, let canvas, window.attachedSheet == nil, !exitPending else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
        refresh()
    }

    private func applyWindowOptions() {
        guard let window else { return }
        window.level = defaults.bool(forKey: "floating") ? .floating : .normal
        if defaults.bool(forKey: "allSpaces") { window.collectionBehavior.insert(.canJoinAllSpaces) }
        else { window.collectionBehavior.remove(.canJoinAllSpaces) }
    }

    private func saveFrame() {
        guard let window else { return }
        defaults.set(NSStringFromRect(window.frame), forKey: "frame")
        defaults.set(Double(zoom), forKey: "zoom")
    }

    private func fit() {
        guard let window, let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let center = NSPoint(x: window.frame.midX, y: window.frame.midY)
        let frame = fittedFrame(pixels: pixels, zoom: zoom, area: screen.visibleFrame,
                                scale: screen.backingScaleFactor, center: center)
        if window.frame != frame { window.setFrame(frame, display: true) }
        canvas?.needsLayout = true
    }

    @objc private func screensChanged(_ notification: Notification) {
        if window == nil { createWindowIfPossible() }
        else { fit(); refresh() }
    }

    func windowDidChangeBackingProperties(_ notification: Notification) { fit() }
    func windowDidChangeScreen(_ notification: Notification) { fit() }
    func windowDidMove(_ notification: Notification) { saveFrame() }
    func windowDidMiniaturize(_ notification: Notification) {
        canvas?.cancelAdjustment()
        canvas?.releaseInput()
        refresh()
    }
    func windowDidDeminiaturize(_ notification: Notification) { refresh() }
    func windowDidBecomeKey(_ notification: Notification) { refresh() }
    func windowDidResignKey(_ notification: Notification) {
        canvas?.cancelAdjustment()
        if defaults.bool(forKey: "backgroundControl") { canvas?.releaseInput() }
        refresh()
    }
    func applicationDidHide(_ notification: Notification) {
        canvas?.cancelAdjustment()
        canvas?.releaseInput()
        refresh()
    }
    func applicationDidUnhide(_ notification: Notification) { refresh() }
    func applicationDidBecomeActive(_ notification: Notification) { refresh() }
    func applicationDidResignActive(_ notification: Notification) {
        canvas?.cancelAdjustment()
        if defaults.bool(forKey: "backgroundControl") { canvas?.releaseInput() }
        refresh()
    }

    func windowWillBeginSheet(_ notification: Notification) {
        sheetOpening = true
        canvas?.cancelAdjustment()
        refresh()
    }

    func windowDidEndSheet(_ notification: Notification) {
        sheetOpening = false
        refresh()
        // The interruption prompt closes when the user makes a choice. Start
        // the I/O budget only then, never while they are reading the prompt.
        DispatchQueue.main.async { [weak self, weak attempt = termination] in
            guard let self else { return }
            if self.transfer?.busy == true { attempt?.waitForIO() }
            self.refresh()
        }
    }

    // The notification object is the root menu of a tracking session. Duplicate
    // begins and out-of-order ends must not unpause another active menu.
    @objc private func menuBegan(_ notification: Notification) {
        guard window != nil, let menu = notification.object as? NSMenu else { return }
        if trackingMenus.insert(ObjectIdentifier(menu)).inserted { refresh() }
    }

    @objc private func menuEnded(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        if trackingMenus.remove(ObjectIdentifier(menu)) != nil { refresh() }
    }

    private func route(window: PixelWindow, canvas: PixelView, ignoringMenu: Bool = false) -> InputRoutingState {
        if exitPending || sheetOpening || window.attachedSheet != nil { return .sheetOpen }
        if !ignoringMenu && !trackingMenus.isEmpty { return .menuOpen }
        if canvas.isAdjustingWindow { return .resizeMode }
        if !video.isLive {
            switch video.state {
            case .waitingForPermission, .configuring, .waitingForFirstFrame: return .waitingForVideo
            default: return .videoOffline(video.message)
            }
        }
        guard !switchingVideo, pairing.path(for: video) != nil else { return .pairingUnconfirmed }
        if manuallyDisconnected { return .keyboardOffline("键鼠已手动断开") }
        switch keyboard.phase {
        case .failed(let reason): return .keyboardOffline(reason)
        case .disconnected: return .keyboardOffline("键鼠未连接")
        case .waitingForTarget: return .waitingForTarget
        case .ready:
            guard pairing.matches(video, activePath: keyboard.activePath) else { return .pairingUnconfirmed }
        default: return .checkingKeyboard
        }
        if defaults.bool(forKey: "backgroundControl") {
            guard !NSApp.isHidden, window.isVisible, !window.isMiniaturized, !NSScreen.screens.isEmpty else { return .windowInactive }
        } else {
            guard NSApp.isActive, window.isKeyWindow, !NSScreen.screens.isEmpty else { return .windowInactive }
            guard window.firstResponder === canvas else { return .canvasUnfocused }
        }
        return typing == nil ? .forwarding : .typingText
    }

    private var videoLine: String {
        if let size = video.size { return "画面在线 · \(Int(size.width)) × \(Int(size.height))" }
        return video.message
    }

    private var videoNeedsRetry: Bool {
        switch video.state {
        case .permissionDenied, .waitingForDevice, .stalled, .interrupted, .disconnected, .stopped: return true
        default: return false
        }
    }

    private var keyboardLine: String {
        if video.isLive && (switchingVideo || pairing.path(for: video) == nil) {
            return InputRoutingState.pairingUnconfirmed.statusSummary
        }
        if manuallyDisconnected { return "键鼠已手动断开" }
        switch keyboard.phase {
        case .failed(let reason): return "键鼠离线 · \(reason)"
        case .disconnected: return "键鼠串口未连接"
        case .connecting, .verifying: return "正在检查键鼠串口…"
        case .waitingForTarget: return "等待被控机 USB 键鼠…"
        case .neutralizing: return keyboard.error.isEmpty ? "正在释放键鼠…" : keyboard.error
        case .closing: return "正在断开键鼠…"
        case .ready: return keyboard.lastInputWarning ?? "键鼠已连接"
        }
    }

    private func inputLine(for state: InputRoutingState) -> String {
        switch state {
        case .forwarding: return keyboard.lastInputWarning ?? state.statusSummary
        case .windowInactive: return "窗口未激活，点击画面恢复控制"
        case .canvasUnfocused: return "画面未聚焦，点击画面恢复控制"
        case .menuOpen: return "菜单打开中，暂停转发"
        case .typingText:
            guard let typing else { return state.statusSummary }
            return "正在逐字键入… \(typing.confirmedCount) / \(typing.totalCount)"
        case .keyboardOffline, .checkingKeyboard, .waitingForTarget: return keyboardLine
        case .videoOffline, .waitingForVideo: return state.statusSummary
        default: return state.statusSummary
        }
    }

    private func refresh() {
        guard let window, let canvas, let hud else { return }
        let background = defaults.bool(forKey: "backgroundControl")
        canvas.allowsBackgroundInput = background
        let state = route(window: window, canvas: canvas)
        if typing != nil && state != .typingText { cancelTyping() }
        canvas.routingState = state
        let input = inputLine(for: state)
        if !trackingMenus.isEmpty {
            menuVideoStatus?.title = videoLine
            menuInputStatus?.title = input == keyboardLine ? keyboardLine : "\(keyboardLine) · \(input)"
        }
        let target = keyboard.connected ? (keyboard.targetAttached ? "被控机 USB 已连接" : "被控机 USB 未就绪") : "被控机 USB 状态未知"
        let port = pairing.path(for: video) ?? "未确认串口"
        var value = [videoLine, "串口 \(port)", keyboardLine, target]
        if state == .forwarding && background && (!NSApp.isActive || !window.isKeyWindow) {
            value.append("键鼠正在转发（后台）")
        } else if input != keyboardLine {
            value.append(input)
        }
        canvas.updateAccessibilityValue(value.joined(separator: "，"))
        let status = !video.isLive && input != keyboardLine ? "\(keyboardLine) · \(input)" : input
        hud.display(videoLine: videoLine, inputLine: status, retryCapture: videoNeedsRetry,
                    retrySerial: pairing.path(for: video) != nil && !switchingVideo &&
                                 !keyboard.connected && keyboard.phase != .connecting,
                    typing: typing, forwarding: canvas.routesInput && keyboard.lastInputWarning == nil)
    }

    @discardableResult
    private func item(_ menu: NSMenu, _ title: String, action: Selector? = nil, enabled: Bool = true,
                      checked: Bool = false, value: Any? = nil) -> NSMenuItem {
        let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.isEnabled = enabled && action != nil
        entry.state = checked ? .on : .off
        entry.representedObject = value
        return entry
    }

    private func submenu(_ title: String, dynamic: Bool = false) -> NSMenu {
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        if dynamic { menu.delegate = self }
        controls.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let window, let canvas, !exitPending else { return }
        menu.removeAllItems()
        let idle = window.attachedSheet == nil && typing == nil
        if menu === deviceMenu {
            let devices = capture.availableDevices()
            let selected = video.activeDeviceUniqueID ?? capture.selectedDeviceUniqueID
            for device in devices {
                let title = devices.count > 1 ? "\(device.localizedName) · \(device.uniqueID)" : device.localizedName
                item(menu, title, action: #selector(selectVideo(_:)), enabled: idle,
                     checked: selected == device.uniqueID, value: device.uniqueID)
            }
            if devices.isEmpty { item(menu, "没有可用的 NanoKVM 视频设备") }
            return
        }
        if menu === portMenu {
            let paths = serial.available()
            for path in paths {
                let choice = VideoSerialPairing.Choice(video: video, path: path)
                item(menu, path, action: #selector(selectPort(_:)), enabled: idle && !switchingVideo && choice != nil,
                     checked: pairing.path(for: video) == path && !manuallyDisconnected, value: choice)
            }
            if paths.isEmpty { item(menu, "没有可用的 CH340 串口") }
            menu.addItem(.separator())
            item(menu, "断开键鼠", action: #selector(disconnectInput), enabled: idle && !manuallyDisconnected)
            return
        }
        guard menu === controls else { return }
        let state = canvas.routingState
        let reason = inputLine(for: state)
        menuVideoStatus = item(menu, videoLine)
        menuInputStatus = item(menu, reason == keyboardLine ? keyboardLine : "\(keyboardLine) · \(reason)")
        item(menu, "重连画面", action: #selector(reconnectVideo), enabled: idle)
        item(menu, "重连键鼠", action: #selector(reconnectInput),
             enabled: idle && !switchingVideo && pairing.path(for: video) != nil)
        if keyboard.lastInputWarning != nil {
            item(menu, "清除输入丢失提示", action: #selector(clearInputWarning))
        }
        menu.addItem(.separator())
        item(menu, "恢复原生大小 (1:1)", action: #selector(restoreNativeSize), enabled: idle)
        item(menu, canvas.magnified ? "退出局部放大" : "局部放大 2×", action: #selector(toggleMagnification), enabled: idle)
        item(menu, "锁定窗口尺寸", action: #selector(toggleResizeLock), enabled: idle, checked: canvas.resizeLocked)
            .toolTip = "转发时，画面边缘也可操作被控机"
        item(menu, "窗口置顶", action: #selector(toggleFloating), checked: window.level == .floating)
        item(menu, "在所有桌面显示", action: #selector(toggleSpaces), checked: window.collectionBehavior.contains(.canJoinAllSpaces))
        item(menu, "允许后台转发", action: #selector(toggleBackgroundControl),
             checked: defaults.bool(forKey: "backgroundControl"))
            .toolTip = "窗口在后台可见时也接收直接发给本应用的键鼠操作，不抢占前台焦点"
        menu.addItem(.separator())
        let ready = route(window: window, canvas: canvas, ignoringMenu: true).allowsForwarding
        let keys = submenu("发送特殊组合键")
        for combo in SpecialKeyCombo.allCases {
            let title: String
            switch combo {
            case .ctrlAltDelete: title = "Ctrl + Alt + Del"
            case .winL: title = "Win + L"
            case .altTab: title = "Alt + Tab"
            case .printScreen: title = "Print Screen"
            case .ctrlShiftEsc: title = "Ctrl + Shift + Esc"
            case .winTab: title = "Win + Tab"
            }
            item(keys, title, action: #selector(sendCombo(_:)), enabled: ready, value: combo)
        }
        item(menu, "将剪贴板英文文本逐字键入…", action: #selector(offerTyping), enabled: ready)
        menu.addItem(.separator())
        deviceMenu = submenu("视频设备", dynamic: true)
        portMenu = submenu("键鼠串口", dynamic: true)
        item(menu, "选择中转 U 盘…", action: #selector(chooseDrive), enabled: idle && transfer?.canDrop == true)
    }

    @objc fileprivate func reconnectVideo() {
        guard window != nil, !exitPending else { return }
        capture.reconnect()
        focusCanvas()
    }

    @objc fileprivate func reconnectInput() {
        guard window != nil, !exitPending, !switchingVideo, pairing.path(for: video) != nil else { return }
        manuallyDisconnected = false
        connectPairedInput(force: true)
        focusCanvas()
    }

    @objc private func clearInputWarning() { serial.clearInputWarning() }

    @objc private func disconnectInput() {
        guard window != nil, !exitPending else { return }
        manuallyDisconnected = true
        serial.setVideoLive(false)
        refresh()
    }

    @objc private func selectVideo(_ sender: NSMenuItem) {
        guard window != nil, !exitPending, let id = sender.representedObject as? String else { return }
        // Revoke the old stream before AVFoundation starts its asynchronous switch.
        switchingVideo = true
        serial.setVideoLive(false)
        refresh()
        capture.selectDevice(uniqueID: id)
        focusCanvas()
    }

    @objc private func selectPort(_ sender: NSMenuItem) {
        guard window != nil, !exitPending, !switchingVideo,
              let choice = sender.representedObject as? VideoSerialPairing.Choice else { return }
        var confirmed = false
        capture.liveSignal.whileLive(video) { confirmed = pairing.confirm(choice, for: video) }
        guard confirmed else { return }
        serial.setVideoLive(false)
        defaults.set(pairing.saved, forKey: VideoSerialPairing.defaultsKey)
        manuallyDisconnected = false
        connectPairedInput(force: true)
        focusCanvas()
    }

    @objc private func restoreNativeSize() {
        guard let canvas else { return }
        if canvas.magnified { canvas.toggleMagnification() }
        zoom = 1
        fit()
        saveFrame()
    }

    @objc private func toggleMagnification() { canvas?.toggleMagnification() }
    @objc private func chooseDrive() { transfer?.chooseDrive() }

    @objc private func toggleBackgroundControl() {
        let enabled = !defaults.bool(forKey: "backgroundControl")
        defaults.set(enabled, forKey: "backgroundControl")
        canvas?.allowsBackgroundInput = enabled
        if !enabled { canvas?.releaseInput() }
        refresh()
    }

    @objc private func toggleResizeLock() {
        guard let canvas else { return }
        canvas.resizeLocked.toggle()
        defaults.set(canvas.resizeLocked, forKey: "resizeLocked")
    }

    @objc private func toggleFloating() {
        guard let window else { return }
        defaults.set(window.level != .floating, forKey: "floating")
        applyWindowOptions()
    }

    @objc private func toggleSpaces() {
        guard let window else { return }
        defaults.set(!window.collectionBehavior.contains(.canJoinAllSpaces), forKey: "allSpaces")
        applyWindowOptions()
    }

    // Run only after menu tracking / sheet completion, on the originally selected device.
    private func whenReady(_ action: @escaping @MainActor (Controller, SerialSnapshot) -> Void) {
        let captureGeneration = video.generation
        let portGeneration = keyboard.generation
        let target = targetSession
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.exitPending else { return }
                self.refresh()
                let current = self.serial.snapshot
                guard self.canvas?.routesInput == true, self.video.generation == captureGeneration,
                      self.pairing.matches(self.video, activePath: current.activePath), current.autoConnectEnabled,
                      current.ready, current.targetAttached, current.generation == portGeneration,
                      self.targetSession == target else {
                    NSSound.beep()
                    return
                }
                action(self, current)
            }
        }
    }

    @objc private func sendCombo(_ sender: NSMenuItem) {
        guard let combo = sender.representedObject as? SpecialKeyCombo else { return }
        whenReady { controller, _ in
            // The combo already ends with a neutral report. A subsequent reset would discard it.
            controller.serial.sendSpecialCombo(combo)
        }
    }

    private func message(_ title: String, _ detail: String) {
        guard let window, !exitPending else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "好")
        alert.beginSheetModal(for: window)
    }

    @objc private func offerTyping() {
        whenReady { controller, connection in
            guard let window = controller.window else { return }
            guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
                controller.message("剪贴板没有文本", "请先在 Mac 上复制单行英文文本。")
                return
            }
            if let issue = TextTyper.validate(text) {
                controller.message("无法逐字键入", issue.localizedDescription)
                return
            }
            let generation = controller.video.generation
            let target = controller.targetSession
            let alert = NSAlert()
            alert.messageText = "向被控机逐字键入 \(text.utf8.count) 个字符？"
            alert.informativeText = "请确认被控机的输入位置、英文输入法和美式键盘布局。键入时可按 Esc 取消。"
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "开始键入")
            alert.beginSheetModal(for: window) { [weak controller] response in
                guard response == .alertSecondButtonReturn, let controller else { return }
                controller.whenReady { owner, current in
                    guard current.generation == connection.generation, owner.video.generation == generation,
                          owner.targetSession == target else {
                        owner.message("连接已变化，未键入文本", "请确认被控机后重试。")
                        return
                    }
                    owner.startTyping(text)
                }
            }
        }
    }

    private func startTyping(_ text: String) {
        guard typing == nil, canvas?.routesInput == true else { return }
        typing = TextTypingProgress(confirmedCount: 0, totalCount: text.utf8.count, uncertainInFlight: false)
        refresh()
        serial.startTypingASCII(text, onProgress: { [weak self] progress in
            guard let self, self.typing != nil else { return }
            self.typing = progress
            self.refresh()
        }, onComplete: { [weak self] result in
            guard let self else { return }
            self.typing = nil
            self.cancelling = false
            self.refresh()
            let progress = result.progress
            var detail = "已确认键入 \(progress.confirmedCount) / \(progress.totalCount) 个字符。"
            if progress.uncertainInFlight { detail += "下一个字符可能已送达，请在被控机核对。" }
            switch result {
            case .completed: break
            case .cancelled: self.message("已取消逐字键入", detail)
            case .failed(_, let reason): self.message("逐字键入中止", "\(detail)\n\(reason)")
            }
        })
    }

    @objc fileprivate func cancelTyping() {
        guard typing != nil, !cancelling else { return }
        cancelling = true
        serial.cancelTyping()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === window && !exitPending { NSApp.terminate(nil) }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        if window != nil && !exitPending { NSApp.terminate(nil) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !exitPending else { return .terminateLater }
        let attempt = TerminationAttempt { [weak self] outcome in
            guard let self else { return }
            if outcome != .terminated {
                self.termination = nil
                self.refresh()
            }
            NSApp.reply(toApplicationShouldTerminate: outcome == .terminated)
            if outcome == .timedOut, let window = self.window {
                let alert = NSAlert()
                alert.alertStyle = .critical
                alert.messageText = "中转 U 盘正忙，暂无法安全退出，请等待系统完成操作后再试"
                alert.addButton(withTitle: "好")
                alert.beginSheetModal(for: window)
            }
        }
        termination = attempt
        refresh()
        if let transfer, transfer.busy {
            // Once the underlying progress sheet closes, an outstanding close
            // decision can simply mean the user is reading the result alert.
            if let progress = window?.attachedSheet {
                attempt.transferInProgress = { [weak progress] in progress?.sheetParent != nil }
            }
            attempt.withdraw = transfer.confirmInterruptionForClose { [weak self, weak attempt] allow in
                guard let self, let attempt, self.termination === attempt,
                      attempt.transferResolved(allow) else { return }
                self.shutdown(attempt)
            }
        } else {
            shutdown(attempt)
        }
        return .terminateLater
    }

    private func shutdown(_ attempt: TerminationAttempt) {
        guard !shuttingDown else { return }
        shuttingDown = true
        saveFrame()
        capture.stop()
        serial.stopHotplugMonitor()
        serial.releaseAndClose(timeout: 0.35) { confirmed in
            if !confirmed { NSLog("NanoKVM quit: input release was not confirmed before closing serial") }
            attempt.serialClosed()
        }
    }
}
