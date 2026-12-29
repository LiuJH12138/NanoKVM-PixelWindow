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
final class StatusHUD: NSVisualEffectView {
    private let video = NSTextField(labelWithString: "")
    private let input = NSTextField(labelWithString: "")
    private let retryVideo = NSButton(title: "重连画面", target: nil, action: nil)
    private let retryInput = NSButton(title: "重连键鼠", target: nil, action: nil)
    private let openSettings = NSButton(title: "打开系统设置", target: nil, action: nil)
    private let cancel = NSButton(title: "取消", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private let actions = NSStackView()
    var focusCanvas: (() -> Void)?

    init(canvas: NSView, controller: Controller) {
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
            (openSettings, "kvm.openCameraSettings", #selector(Controller.openCameraSettings)),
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
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 10),
            topAnchor.constraint(equalTo: canvas.topAnchor, constant: 4),
            trailingAnchor.constraint(lessThanOrEqualTo: canvas.trailingAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            progress.widthAnchor.constraint(greaterThanOrEqualToConstant: 48)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func fitToCanvas() {
        guard let size = superview?.bounds.size else { return }
        let narrow = size.width < 260
        if (retryVideo.title == "重连") != narrow {
            retryVideo.title = narrow ? "重连" : "重连画面"
            openSettings.title = narrow ? "设置" : "打开系统设置"
        }
        let compact = size.height < 120
        if video.isHidden != compact { video.isHidden = compact }
    }

    func display(videoLine: String, inputLine: String, retryCapture: Bool, retrySerial: Bool,
                 showCameraSettings: Bool, typing: TextTypingProgress?, hidden: Bool, typingIsSecret: Bool = false) {
        isHidden = hidden
        fitToCanvas()
        video.stringValue = videoLine
        video.toolTip = videoLine
        input.stringValue = inputLine
        input.toolTip = inputLine
        toolTip = videoLine + "\n" + inputLine
        // A target may disappear during typing. Reserve the action row for
        // cancellation until the driver has confirmed the pending release.
        retryVideo.isHidden = typing != nil || !retryCapture
        retryInput.isHidden = typing != nil || !retrySerial || retryCapture || showCameraSettings
        openSettings.isHidden = typing != nil || !showCameraSettings
        cancel.isHidden = typing == nil
        progress.isHidden = typing == nil || typingIsSecret
        actions.isHidden = !retryCapture && !retrySerial && !showCameraSettings && typing == nil
        if let typing, !typingIsSecret {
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
    private let audio = AudioMonitor()
    private let controls = NSMenu(title: "控制")
    private let statusMenu = NSMenu(title: "NanoKVM 状态栏")
    private let defaults = UserDefaults.standard
    private lazy var pairing = VideoSerialPairing(saved: defaults.dictionary(forKey: VideoSerialPairing.defaultsKey)
                                                   as? [String: String] ?? [:])
    private var window: PixelWindow?
    private var canvas: PixelView?
    private var transfer: USBTransfer?
    private var hud: StatusHUD?
    private var quickBar: QuickToolbarView?
    private var toast: ToastBanner?
    private var magnifyBadge: MagnifyBadgeView?
    private var statusItem: NSStatusItem?
    private var focusObservation: NSKeyValueObservation?
    private var trackingMenus = Set<ObjectIdentifier>()
    private var deviceMenu: NSMenu?
    private var portMenu: NSMenu?
    private var audioDeviceMenu: NSMenu?
    private var menuVideoStatus: NSMenuItem?
    private var menuInputStatus: NSMenuItem?
    private var closeMenuItem: NSMenuItem?
    private var sheetOpening = false
    private var termination: TerminationAttempt?
    private var exitPending: Bool { termination != nil }
    private var shuttingDown = false
    private var manuallyDisconnected = false
    private var switchingVideo = false
    private var targetSession: UInt64 = 0
    private var typing: TextTypingProgress?
    private var typingIsSecret = false
    private var typingSilent = false
    private var typingJobId: String?
    private var typingCompletionWaiter: ((TextTypingResult) -> Void)?
    private var lastTypingStatus: AutomationTypingStatus?
    private var automationServer: AutomationServer?
    private var appNapActivity: NSObjectProtocol?
    private var mouseActionInFlight = false
    private var activeMouseCancel: (() -> Void)?
    private var lastManualInputNs: UInt64 = 0
    private var lastAutomationNs: UInt64 = 0
    private var cancelling = false
    private var pixels = CGSize(width: 1920, height: 1080)
    private var zoom: CGFloat = 1
    private var metrics: CaptureMetrics?
    private var audioState: AudioMonitorState = .off
    private var viewOnlyMode = false
    private var screenSession = ScreenSession()
    private var frozen: Bool { screenSession.pause == .frozen }
    private var selectingForOCR: Bool { screenSession.pause == .selectingRegion }
    private var canStartOCR: Bool { !switchingVideo && video.isLive && screenSession.canStartOCR }
    private var optionPeek = false
    private var toolbarHideWork: DispatchWorkItem?
    private var isFullScreen = false
    private var savedWindowedFrame: NSRect?
    private var savedWindowedZoom: CGFloat = 1
    private var savedPresentationOptions: NSApplication.PresentationOptions = []
    private var lastSnapToastTime: TimeInterval = 0
    private var video = CaptureSnapshot(state: .waitingForPermission, generation: 0,
                                        activeDeviceUniqueID: nil, message: "正在等待画面…")
    private lazy var keyboard = serial.snapshot

    private var pinnedToolbar: Bool { defaults.bool(forKey: "pinnedToolbar") }
    private var showsFocusBorder: Bool {
        defaults.object(forKey: "showsFocusBorder") == nil ? true : defaults.bool(forKey: "showsFocusBorder")
    }
    private var showsShadow: Bool { defaults.bool(forKey: "showsShadow") }
    private var showsMenuBarIcon: Bool {
        defaults.object(forKey: "showsMenuBarIcon") == nil ? true : defaults.bool(forKey: "showsMenuBarIcon")
    }
    private var audioOnlyWhenActive: Bool {
        defaults.object(forKey: "audioOnlyWhenActive") == nil ? true : defaults.bool(forKey: "audioOnlyWhenActive")
    }
    private var audioVolume: Float {
        defaults.object(forKey: "audioVolume") == nil ? 0.85 : defaults.float(forKey: "audioVolume")
    }
    private var keyboardMappingMode: KeyboardMappingMode {
        defaults.string(forKey: "keyboardMappingMode").flatMap(KeyboardMappingMode.init(rawValue:)) ?? .standard
    }
    private var cmdVPastesRemote: Bool { defaults.bool(forKey: "cmdVPastesRemote") }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let appMenu = NSMenu()
        menu.addItem(withTitle: "NanoKVM", action: nil, keyEquivalent: "").submenu = appMenu
        appMenu.addItem(withTitle: "隐藏 NanoKVM 原生窗口", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h").target = NSApp
        appMenu.addItem(.separator())
        let closeItem = appMenu.addItem(withTitle: "关闭窗口并退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "w")
        closeItem.target = NSApp
        closeMenuItem = closeItem
        let quitItem = appMenu.addItem(withTitle: "退出 NanoKVM 原生窗口", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitItem.target = NSApp
        updateCloseMenuShortcut()
        menu.addItem(withTitle: controls.title, action: nil, keyEquivalent: "").submenu = controls
        controls.delegate = self
        controls.autoenablesItems = false
        NSApp.mainMenu = menu

        statusMenu.delegate = self
        statusMenu.autoenablesItems = false
        applyStatusItemPreference()

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(screensChanged(_:)),
                           name: NSApplication.didChangeScreenParametersNotification, object: nil)
        center.addObserver(self, selector: #selector(menuBegan(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(menuEnded(_:)), name: NSMenu.didEndTrackingNotification, object: nil)
        #if !PIXELWINDOW_TEST_RUNNER
        appNapActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "NanoKVM live HDMI video capture and low-latency HID automation"
        )
        let server = AutomationServer { [weak self] request, reply in
            guard let self else {
                reply(AutomationResponse(ok: false, error: "应用已退出。"))
                return
            }
            self.handleAutomationRequest(request, reply: reply)
        }
        if server.start() { automationServer = server }
        // Warm up Vision OCR CoreML models on a low-priority background queue so the
        // first CLI OCR call never hits cold-start timeout.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, !self.exitPending, !self.shuttingDown else { return }
            ScreenTools.warmUpOCR()
        }
        #endif
        createWindowIfPossible()
    }

    private func applyStatusItemPreference() {
        if showsMenuBarIcon {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                item.button?.image = NSImage(systemSymbolName: "display", accessibilityDescription: "NanoKVM 原生窗口")
                item.button?.toolTip = "NanoKVM 原生窗口"
                item.menu = statusMenu
                statusItem = item
            }
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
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
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        applyWindowOptions()

        let canvas = PixelView(session: capture.session, serial: serial)
        self.canvas = canvas
        let transfer = USBTransfer(window: window)
        transfer.canStartTransfer = { [weak self] in
            guard let self else { return false }
            return !self.exitPending && !self.shuttingDown
        }
        self.transfer = transfer
        canvas.resizeLocked = defaults.bool(forKey: "resizeLocked")
        canvas.allowsBackgroundInput = defaults.bool(forKey: "backgroundControl")
        canvas.showLocalCursor = defaults.bool(forKey: "showLocalCursor")
        canvas.showsFocusBorder = showsFocusBorder
        canvas.mappingMode = keyboardMappingMode
        canvas.cmdVPastesRemote = cmdVPastesRemote
        canvas.sourcePixels = pixels

        canvas.onPasteText = { [weak self] text in self?.handleSmartPaste(text) }
        canvas.canDropFiles = { [weak self] in
            guard let self else { return false }
            return self.transfer?.canDrop == true && self.typing == nil && !self.exitPending
        }
        canvas.onDropFiles = { [weak self] urls in self?.transfer?.accept(urls) == true }
        canvas.onResize = { [weak self] width, snappedToNative in
            guard let self, let window = self.window else { return }
            self.zoom = width * window.backingScaleFactor / self.pixels.width
            self.saveFrame()
            if snappedToNative {
                let now = ProcessInfo.processInfo.systemUptime
                if now - self.lastSnapToastTime > 1.2 {
                    self.lastSnapToastTime = now
                    self.toast?.show("100% · 1:1 原生像素（按住 Shift 可自由微调）", duration: 1.4)
                }
            }
        }
        canvas.onAdjustmentChanged = { [weak self] in self?.refresh() }
        canvas.onRestore = { [weak self] in self?.restoreNativeSize() }
        canvas.onCancelTyping = { [weak self] in self?.cancelTyping() }
        canvas.onActivate = { [weak self] in self?.focusCanvas() }
        canvas.onMagnificationChanged = { [weak self] scale in
            guard let self else { return }
            self.magnifyBadge?.update(scale: scale)
            self.refresh()
        }
        canvas.onOptionPeekChanged = { [weak self] peeking in
            guard let self else { return }
            self.optionPeek = peeking
            self.updateQuickBarVisibility()
        }
        canvas.onRequestContextMenu = { [weak self] event in
            guard let self, let canvas = self.canvas else { return }
            self.menuNeedsUpdate(self.controls)
            NSMenu.popUpContextMenu(self.controls, with: event, for: canvas)
        }
        canvas.onRegionSelected = { [weak self] normalizedRect in
            self?.completeOCRSelection(normalizedRect)
        }
        canvas.onRegionCancelled = { [weak self] in
            self?.cancelOCRSelection()
        }
        canvas.onManualInput = { [weak self] in
            self?.lastManualInputNs = DispatchTime.now().uptimeNanoseconds
        }

        window.contentView = canvas
        window.delegate = self

        let quickBar = QuickToolbarView(canvas: canvas)
        quickBar.onOCR = { [weak self] in self?.beginRegionOCR() }
        quickBar.onScreenshotCopy = { [weak self] in self?.copyNativeScreenshot() }
        quickBar.onQuickText = { [weak self] in self?.openQuickSendText() }
        quickBar.onToggleMagnify = { [weak self] in self?.toggleMagnification() }
        quickBar.onToggleViewOnly = { [weak self] in self?.toggleViewOnly() }
        quickBar.onToggleFreeze = { [weak self] in self?.toggleFreezeFrame() }
        quickBar.onToggleAudio = { [weak self] in self?.toggleAudioMonitor() }
        quickBar.onRestoreNative = { [weak self] in self?.restoreNativeSize() }
        quickBar.onToggleFullScreen = { [weak self] in self?.toggleFullScreen() }
        quickBar.onToggleFloating = { [weak self] in self?.toggleFloating() }
        quickBar.onShowMenu = { [weak self] anchor in
            guard let self else { return }
            self.menuNeedsUpdate(self.controls)
            self.controls.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: anchor)
        }
        quickBar.onHoverChanged = { [weak self] _ in self?.updateQuickBarVisibility() }
        quickBar.setVisible(false, animated: false)
        self.quickBar = quickBar

        let toast = ToastBanner(canvas: canvas)
        self.toast = toast

        let magnifyBadge = MagnifyBadgeView(canvas: canvas)
        magnifyBadge.onReset = { [weak self] in self?.canvas?.resetMagnification() }
        self.magnifyBadge = magnifyBadge
        toast.badge = magnifyBadge

        let hud = StatusHUD(canvas: canvas, controller: self)
        hud.focusCanvas = { [weak self] in
            guard let self else { return }
            if self.keyboard.lastInputWarning != nil { self.serial.clearInputWarning() }
            self.focusCanvas()
        }
        self.hud = hud
        canvas.onOverlayLayout = { [weak quickBar, weak toast, weak hud] in
            quickBar?.fitToCanvas()
            toast?.fitToCanvas()
            hud?.fitToCanvas()
        }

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
                old.generation != snapshot.generation || old.leds != snapshot.leds {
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
            self.canvas?.sourcePixels = size
            self.canvas?.aspect = size.width / size.height
            if !self.isFullScreen { self.fit() }
        }
        capture.onMetrics = { [weak self] metrics in
            guard let self, !self.shuttingDown else { return }
            self.metrics = metrics
            self.updateQuickBarState()
            if self.hud?.isHidden == false || !self.trackingMenus.isEmpty { self.refresh() }
        }
        capture.onSnapshot = { [weak self] snapshot in
            guard let self, !self.shuttingDown else { return }
            if self.switchingVideo && snapshot.generation == self.video.generation { return }
            self.switchingVideo = false
            let changed = snapshot.activeDeviceUniqueID != self.video.activeDeviceUniqueID ||
                          snapshot.generation != self.video.generation
            let becameLive = snapshot.isLive && (changed || !self.video.isLive)
            if changed || !snapshot.isLive { self.invalidateScreen() }
            self.video = snapshot
            self.pairing.observe(snapshot)
            if becameLive { self.connectPairedInput() }
            self.refresh()
        }
        audio.shouldMute = { [weak self] in self?.audioShouldMute ?? true }
        updateAudioMutePolicy()
        audio.setVolume(audioVolume)
        audio.onStateChanged = { [weak self] state in
            guard let self, !self.shuttingDown else { return }
            self.audioState = state
            if case .permissionDenied = state {
                self.toast?.show("麦克风权限未开启，无法监听 HDMI 音频", duration: 3.0)
            } else {
                switch state {
                case .noDevice, .ambiguous, .boundDeviceMissing, .failed, .interrupted:
                    self.toast?.show(state.summary, duration: 3)
                default: break
                }
            }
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
        window.hasShadow = showsShadow && !isFullScreen
        if !isFullScreen {
            window.level = defaults.bool(forKey: "floating") ? .floating : .normal
        }
        if defaults.bool(forKey: "allSpaces") { window.collectionBehavior.insert(.canJoinAllSpaces) }
        else { window.collectionBehavior.remove(.canJoinAllSpaces) }
    }

    private var audioShouldMute: Bool {
        AudioPlaybackPolicy.shouldMute(onlyWhenActive: audioOnlyWhenActive, appActive: NSApp.isActive,
            hidden: NSApp.isHidden, keyWindow: window?.isKeyWindow == true, visible: window?.isVisible == true,
            minimized: window?.isMiniaturized != false)
    }

    private func updateAudioMutePolicy() {
        audio.setTemporarilyMuted(audioShouldMute)
    }

    private func saveFrame() {
        guard let window, !isFullScreen else { return }
        defaults.set(NSStringFromRect(window.frame), forKey: "frame")
        defaults.set(Double(zoom), forKey: "zoom")
    }

    private func fit() {
        guard let window, !isFullScreen, let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let center = NSPoint(x: window.frame.midX, y: window.frame.midY)
        let frame = fittedFrame(pixels: pixels, zoom: zoom, area: screen.visibleFrame,
                                scale: screen.backingScaleFactor, center: center)
        if window.frame != frame { window.setFrame(frame, display: true) }
        canvas?.needsLayout = true
    }

    @objc private func screensChanged(_ notification: Notification) {
        if window == nil {
            createWindowIfPossible()
        } else if isFullScreen, let window, let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first {
            window.setFrame(screen.frame, display: true)
            refresh()
        } else {
            fit()
            refresh()
        }
    }

    private func syncPresentationOptions() {
        let shouldHideSystemChrome = isFullScreen && !shuttingDown && !NSApp.isHidden &&
            NSApp.isActive && window?.isKeyWindow == true && window?.isMiniaturized == false
        NSApp.presentationOptions = shouldHideSystemChrome
            ? savedPresentationOptions.union([.autoHideMenuBar, .autoHideDock])
            : savedPresentationOptions
    }

    func windowDidChangeBackingProperties(_ notification: Notification) { if !isFullScreen { fit() } }
    func windowDidChangeScreen(_ notification: Notification) { if !isFullScreen { fit() } }
    func windowDidMove(_ notification: Notification) { saveFrame() }
    func windowDidMiniaturize(_ notification: Notification) {
        canvas?.cancelAdjustment()
        canvas?.releaseInput()
        syncPresentationOptions()
        updateAudioMutePolicy()
        refresh()
    }
    func windowDidDeminiaturize(_ notification: Notification) {
        syncPresentationOptions()
        updateAudioMutePolicy()
        refresh()
    }
    func windowDidBecomeKey(_ notification: Notification) {
        syncPresentationOptions()
        updateAudioMutePolicy()
        refresh()
    }
    func windowDidResignKey(_ notification: Notification) {
        canvas?.cancelAdjustment()
        syncPresentationOptions()
        if defaults.bool(forKey: "backgroundControl") {
            if typing != nil { canvas?.resetLocalModifiersOnly() }
            else { canvas?.releaseInput() }
        }
        updateAudioMutePolicy()
        refresh()
    }
    func applicationDidHide(_ notification: Notification) {
        canvas?.cancelAdjustment()
        canvas?.releaseInput()
        syncPresentationOptions()
        updateAudioMutePolicy()
        refresh()
    }
    func applicationDidUnhide(_ notification: Notification) {
        syncPresentationOptions()
        updateAudioMutePolicy()
        refresh()
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        syncPresentationOptions()
        updateAudioMutePolicy()
        refresh()
    }
    func applicationDidResignActive(_ notification: Notification) {
        canvas?.cancelAdjustment()
        syncPresentationOptions()
        if defaults.bool(forKey: "backgroundControl") {
            if typing != nil { canvas?.resetLocalModifiersOnly() }
            else { canvas?.releaseInput() }
        }
        updateAudioMutePolicy()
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
        if let pause = screenSession.pause { return pause }
        if viewOnlyMode { return .viewOnly }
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
        if let metrics, video.isLive { return "画面在线 · \(metrics.summary)" }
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
        case .ready:
            if let warning = keyboard.lastInputWarning { return warning }
            var tags: [String] = []
            if keyboard.leds?.capsLock == true { tags.append("Caps") }
            if keyboard.leds?.numLock == true { tags.append("Num") }
            return tags.isEmpty ? "键鼠已连接" : "键鼠已连接 · \(tags.joined(separator: "/"))"
        }
    }

    private func updateCloseMenuShortcut() {
        // Avoid accidental Cmd+W quit while paused when the user trains muscle memory for remote Ctrl+W.
        closeMenuItem?.keyEquivalent = keyboardMappingMode == .standard ? "w" : ""
    }

    private func inputLine(for state: InputRoutingState) -> String {
        switch state {
        case .forwarding: return keyboard.lastInputWarning ?? state.statusSummary
        case .windowInactive: return "窗口未激活，点击画面恢复控制"
        case .canvasUnfocused: return "画面未聚焦，点击画面恢复控制"
        case .menuOpen: return "菜单打开中，暂停转发"
        case .typingText:
            guard let typing else { return state.statusSummary }
            if typingIsSecret { return "正在键入密码…" }
            return "正在逐字键入… \(typing.confirmedCount) / \(typing.totalCount)"
        case .keyboardOffline, .checkingKeyboard, .waitingForTarget: return keyboardLine
        case .videoOffline, .waitingForVideo: return state.statusSummary
        default: return state.statusSummary
        }
    }

    private func updateQuickBarState() {
        guard let canvas, let quickBar else { return }
        let dotColor: NSColor
        switch canvas.routingState {
        case .forwarding: dotColor = .systemGreen
        case .viewOnly: dotColor = .systemBlue
        case .frozen, .selectingRegion: dotColor = .systemOrange
        case .videoOffline, .keyboardOffline, .waitingForTarget, .pairingUnconfirmed: dotColor = .systemRed
        default: dotColor = .systemYellow
        }
        let metricsText: String
        if let metrics, video.isLive {
            metricsText = "\(metrics.height)p · \(metrics.displayRateText)"
        } else if let size = video.size {
            metricsText = "\(Int(size.height))p"
        } else {
            metricsText = "离线"
        }
        let state = QuickToolbarView.State(
            dotColor: dotColor,
            metricsText: metricsText,
            capsLock: keyboard.leds?.capsLock == true,
            numLock: keyboard.leds?.numLock == true,
            magnified: canvas.magnified,
            magnificationScale: canvas.magnificationScale,
            viewOnly: viewOnlyMode,
            frozen: frozen,
            audioOn: audio.desiredEnabled,
            floating: window?.level == .floating,
            fullScreen: isFullScreen,
            mappingShortTitle: keyboardMappingMode.shortTitle,
            videoLive: video.isLive,
            inputReady: keyboard.ready
        )
        quickBar.update(state)
    }

    private func updateQuickBarVisibility() {
        guard let quickBar, let canvas else { return }
        toolbarHideWork?.cancel()
        toolbarHideWork = nil
        if hud?.isHidden == false || selectingForOCR || canvas.isSelectingRegion || window?.attachedSheet != nil {
            quickBar.setVisible(false, animated: false)
            return
        }
        let shouldShow = pinnedToolbar || optionPeek || quickBar.isHovered || viewOnlyMode || frozen
        if shouldShow {
            quickBar.setVisible(true)
        } else {
            let work = DispatchWorkItem { [weak self] in
                guard let self, let bar = self.quickBar else { return }
                let keep = self.pinnedToolbar || self.optionPeek || bar.isHovered || self.viewOnlyMode || self.frozen
                if !keep { bar.setVisible(false) }
            }
            toolbarHideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250), execute: work)
        }
    }

    private func refresh() {
        guard let window, let canvas, let hud else { return }
        let background = defaults.bool(forKey: "backgroundControl")
        canvas.allowsBackgroundInput = background
        canvas.mappingMode = keyboardMappingMode
        canvas.cmdVPastesRemote = cmdVPastesRemote
        canvas.showsFocusBorder = showsFocusBorder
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
        let status = !video.isLive && input != keyboardLine ? "\(keyboardLine) · \(input)" :
            (typing == nil ? keyboard.lastInputWarning ?? input : input)
        let needsHUD = videoNeedsRetry || keyboard.lastInputWarning != nil || typing != nil ||
            (video.isLive && !keyboard.connected && pairing.path(for: video) != nil)
        let hideHUD = state == .selectingRegion || (!needsHUD && (canvas.routesInput || state == .viewOnly || state == .frozen))
        hud.display(videoLine: videoLine, inputLine: status, retryCapture: videoNeedsRetry,
                    retrySerial: pairing.path(for: video) != nil && !switchingVideo &&
                                 !keyboard.connected && keyboard.phase != .connecting,
                    showCameraSettings: video.state == .permissionDenied,
                    typing: typing, hidden: hideHUD, typingIsSecret: typingIsSecret)
        updateQuickBarState()
        updateQuickBarVisibility()
        updateStatusItemIcon()
    }

    private func updateStatusItemIcon() {
        guard let button = statusItem?.button else { return }
        let symbol: String
        if !video.isLive {
            symbol = "display.trianglebadge.exclamationmark"
        } else if viewOnlyMode {
            symbol = "lock.display"
        } else if frozen {
            symbol = "snowflake"
        } else {
            symbol = "display"
        }
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "NanoKVM 原生窗口")
    }

    @discardableResult
    private func item(_ menu: NSMenu, _ title: String, action: Selector? = nil, enabled: Bool = true,
                      checked: Bool = false, value: Any? = nil, keyEquivalent: String = "") -> NSMenuItem {
        let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: keyEquivalent)
        entry.target = self
        entry.isEnabled = enabled && action != nil
        entry.state = checked ? .on : .off
        entry.representedObject = value
        return entry
    }

    private func submenu(_ parent: NSMenu, _ title: String, dynamic: Bool = false) -> NSMenu {
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        if dynamic { menu.delegate = self }
        parent.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let window, let canvas, !exitPending, !shuttingDown else { return }
        let idle = window.attachedSheet == nil && typing == nil

        if menu === statusMenu {
            buildStatusMenu(menu, window: window, canvas: canvas, idle: idle)
            return
        }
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
        if menu === audioDeviceMenu {
            let saved = audio.selectedDeviceUniqueID
            item(menu, "自动选择 NanoKVM 音频设备", action: #selector(selectAudioDevice(_:)),
                 enabled: idle, checked: saved == nil, value: "")
            menu.addItem(.separator())
            let devices = audio.availableDevices()
            for dev in devices {
                let tag = dev.looksLikeNanoKVM ? "（推荐）" : ""
                let name = devices.filter { $0.localizedName == dev.localizedName }.count > 1
                    ? "\(dev.localizedName) · \(dev.uniqueID)" : dev.localizedName
                item(menu, "\(name)\(tag)", action: #selector(selectAudioDevice(_:)),
                     enabled: idle, checked: saved == dev.uniqueID, value: dev.uniqueID)
            }
            if devices.isEmpty {
                item(menu, "开启音频监听并授权后可列出设备")
            }
            return
        }
        guard menu === controls else { return }
        buildControlsMenu(menu, window: window, canvas: canvas, idle: idle)
    }

    private func buildStatusMenu(_ menu: NSMenu, window: PixelWindow, canvas: PixelView, idle: Bool) {
        item(menu, videoLine)
        item(menu, keyboardLine)
        if audioState != .off { item(menu, audioState.summary) }
        menu.addItem(.separator())
        let visible = window.isVisible && !window.isMiniaturized && !NSApp.isHidden
        item(menu, visible ? "置前显示 NanoKVM 窗口" : "显示 NanoKVM 窗口", action: #selector(bringWindowToFront))
        item(menu, isFullScreen ? "退出全屏" : "进入全屏", action: #selector(toggleFullScreen), enabled: idle)
        menu.addItem(.separator())
        item(menu, "框选 OCR 识字复制（Windows → Mac）", action: #selector(beginRegionOCR), enabled: idle && canStartOCR)
        item(menu, "原生截图到剪贴板", action: #selector(copyNativeScreenshot), enabled: idle && video.isLive)
        item(menu, "保存原生 PNG 截图", action: #selector(saveNativeScreenshot), enabled: idle && video.isLive)
        item(menu, "发送普通文本到 Windows…", action: #selector(openQuickSendText), enabled: idle && video.isLive)
        item(menu, "发送密码（掩码直输）…", action: #selector(openQuickSendPassword), enabled: idle && video.isLive)
        menu.addItem(.separator())
        item(menu, "仅查看模式（防误触）", action: #selector(toggleViewOnly), checked: viewOnlyMode)
        item(menu, "冻结画面", action: #selector(toggleFreezeFrame), enabled: idle && !selectingForOCR && !switchingVideo && (video.isLive || frozen),
             checked: frozen)
        item(menu, "HDMI 音频监听", action: #selector(toggleAudioMonitor), checked: audio.desiredEnabled)
        item(menu, "窗口置顶", action: #selector(toggleFloating), enabled: !isFullScreen, checked: window.level == .floating)
        menu.addItem(.separator())
        item(menu, "退出 NanoKVM 原生窗口", action: #selector(quitFromMenu))
    }

    private func buildControlsMenu(_ menu: NSMenu, window: PixelWindow, canvas: PixelView, idle: Bool) {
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

        // Screen & OCR (Windows -> Mac)
        let captureTools = submenu(menu, "截图与识字（Windows → Mac）")
        item(captureTools, "框选画面 OCR 识字并复制", action: #selector(beginRegionOCR), enabled: idle && canStartOCR)
        item(captureTools, "整屏 OCR 识字并复制", action: #selector(runFullScreenOCR), enabled: idle && canStartOCR)
        captureTools.addItem(.separator())
        item(captureTools, "原生像素截图到剪贴板", action: #selector(copyNativeScreenshot), enabled: idle && video.isLive)
        item(captureTools, "保存原生 PNG 截图到「图片」", action: #selector(saveNativeScreenshot), enabled: idle && video.isLive)
        item(captureTools, "打开截图文件夹", action: #selector(openScreenshotsFolder))
        captureTools.addItem(.separator())
        item(captureTools, frozen ? "恢复实时画面" : "冻结当前画面",
             action: #selector(toggleFreezeFrame), enabled: idle && !selectingForOCR && !switchingVideo && (video.isLive || frozen),
             checked: frozen)

        // Text & Clipboard (Mac -> Windows)
        let ready = route(window: window, canvas: canvas, ignoringMenu: true).allowsForwarding
        item(menu, "发送普通文本到 Windows…", action: #selector(openQuickSendText), enabled: idle && video.isLive)
        item(menu, "发送密码（掩码直输）…", action: #selector(openQuickSendPassword), enabled: idle && video.isLive)
        item(menu, "将剪贴板英文文本逐字键入…", action: #selector(offerTyping), enabled: ready)

        let keys = submenu(menu, "发送特殊组合键")
        for combo in SpecialKeyCombo.allCases {
            item(keys, combo.title, action: #selector(sendCombo(_:)), enabled: ready, value: combo)
        }
        menu.addItem(.separator())

        // Window layout, zoom, snap & view-only
        let layoutMenu = submenu(menu, "窗口尺寸与贴靠")
        item(layoutMenu, isFullScreen ? "退出全屏" : "沉浸全屏显示", action: #selector(toggleFullScreen), enabled: idle, checked: isFullScreen)
        layoutMenu.addItem(.separator())
        for (label, value) in [
            ("50%（迷你画中画）", CGFloat(0.5)),
            ("75%", CGFloat(0.75)),
            ("100% · 1:1 原生像素", CGFloat(1.0)),
            ("125%", CGFloat(1.25)),
            ("150%", CGFloat(1.5)),
            ("适配屏幕最大", CGFloat(99.0))
        ] {
            let isCurrent = !isFullScreen && abs(zoom - value) < 0.02
            item(layoutMenu, label, action: #selector(applyZoomPreset(_:)), enabled: idle && !isFullScreen,
                 checked: isCurrent, value: Double(value))
        }
        layoutMenu.addItem(.separator())
        for (label, pos) in [
            ("居中", WindowSnapPosition.center),
            ("左半屏", .leftHalf),
            ("右半屏", .rightHalf),
            ("贴靠左上角", .topLeft),
            ("贴靠右上角", .topRight),
            ("贴靠左下角", .bottomLeft),
            ("贴靠右下角", .bottomRight)
        ] {
            item(layoutMenu, label, action: #selector(snapWindow(_:)), enabled: idle && !isFullScreen, value: pos)
        }

        item(menu, "恢复原生大小 (1:1)", action: #selector(restoreNativeSize), enabled: idle)
        let magTitle = canvas.magnified
            ? String(format: "退出局部放大（当前 %.1f×）", canvas.magnificationScale)
            : "局部放大 2×（也可用 ⌥+滚轮 调节）"
        item(menu, magTitle, action: #selector(toggleMagnification), enabled: idle, checked: canvas.magnified)
        item(menu, "仅查看模式（锁定键鼠防误触）", action: #selector(toggleViewOnly), checked: viewOnlyMode)
        item(menu, "锁定窗口尺寸", action: #selector(toggleResizeLock), enabled: idle, checked: canvas.resizeLocked)
            .toolTip = "转发时，画面边缘也可操作被控机"
        item(menu, "窗口置顶", action: #selector(toggleFloating), enabled: !isFullScreen, checked: window.level == .floating)
        item(menu, "在所有桌面显示", action: #selector(toggleSpaces), checked: window.collectionBehavior.contains(.canJoinAllSpaces))
        item(menu, "允许后台转发", action: #selector(toggleBackgroundControl),
             checked: defaults.bool(forKey: "backgroundControl"))
            .toolTip = "窗口在后台可见时也接收直接发给本应用的键鼠操作，不抢占前台焦点"
        menu.addItem(.separator())

        // Keyboard mapping
        let mapMenu = submenu(menu, "键盘映射（\(keyboardMappingMode.shortTitle)）")
        for mode in KeyboardMappingMode.allCases {
            item(mapMenu, mode.title, action: #selector(selectMappingMode(_:)),
                 checked: keyboardMappingMode == mode, value: mode.rawValue)
        }
        mapMenu.addItem(.separator())
        item(mapMenu, "⌘V 直接发送 Windows Ctrl+V", action: #selector(toggleCmdVPastesRemote),
             checked: cmdVPastesRemote)
            .toolTip = "开启后按 Command+V 使用被控机剪贴板；需传 Mac 文字请用「发送普通文本」"

        // HDMI Audio
        let audioMenu = submenu(menu, audioState.isRunning ? "HDMI 音频（监听中）" : "HDMI 音频监听")
        item(audioMenu, audioState.summary)
        item(audioMenu, audio.desiredEnabled ? "关闭 HDMI 音频监听" : "开启 HDMI 音频监听",
             action: #selector(toggleAudioMonitor), checked: audio.desiredEnabled)
        item(audioMenu, "仅窗口活跃时播放音频", action: #selector(toggleAudioOnlyWhenActive),
             checked: audioOnlyWhenActive)
        audioMenu.addItem(.separator())
        for pct in [25, 50, 75, 100] {
            let level = Float(pct) / 100.0
            item(audioMenu, "音量 \(pct)%", action: #selector(selectAudioVolume(_:)),
                 checked: abs(audioVolume - level) < 0.05, value: level)
        }
        audioMenu.addItem(.separator())
        audioDeviceMenu = submenu(audioMenu, "音频输入设备", dynamic: true)

        // Appearance & diagnostics
        let prefMenu = submenu(menu, "界面与诊断")
        item(prefMenu, "固定显示顶部悬浮快捷条", action: #selector(togglePinnedToolbar), checked: pinnedToolbar)
            .toolTip = "关闭时保持无边框纯净画面，按住 Option 键随时显现快捷条"
        item(prefMenu, "显示焦点状态细边框", action: #selector(toggleFocusBorder), checked: showsFocusBorder)
        item(prefMenu, "显示窗口阴影", action: #selector(toggleWindowShadow), checked: showsShadow)
        item(prefMenu, "转发时显示本地光标", action: #selector(toggleShowLocalCursor), checked: canvas.showLocalCursor)
        item(prefMenu, "在顶部菜单栏显示状态图标", action: #selector(toggleMenuBarIcon), checked: showsMenuBarIcon)
        prefMenu.addItem(.separator())
        item(prefMenu, "复制连接诊断信息", action: #selector(copyDiagnostics))

        menu.addItem(.separator())
        deviceMenu = submenu(menu, "视频设备", dynamic: true)
        portMenu = submenu(menu, "键鼠串口", dynamic: true)
        item(menu, "选择中转 U 盘…", action: #selector(chooseDrive), enabled: idle && transfer?.canDrop == true)
    }

    // MARK: - Connection & Hardware Actions

    @objc fileprivate func reconnectVideo() {
        guard window != nil, !exitPending else { return }
        switchingVideo = true
        invalidateScreen()
        serial.setVideoLive(false)
        refresh()
        capture.reconnect()
        focusCanvas()
    }

    @objc fileprivate func reconnectInput() {
        guard window != nil, !exitPending, !switchingVideo, pairing.path(for: video) != nil else { return }
        manuallyDisconnected = false
        connectPairedInput(force: true)
        focusCanvas()
    }

    @objc fileprivate func openCameraSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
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
        invalidateScreen()
        serial.setVideoLive(false)
        refresh()
        capture.selectDevice(uniqueID: id)
        if audio.desiredEnabled {
            toast?.show("视频设备已切换，如需同步切换声音请在「HDMI 音频」核对音频设备", duration: 3.0)
        }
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

    // MARK: - Window, Zoom, Layout & Fullscreen Actions

    @objc private func bringWindowToFront() {
        guard let window else { return }
        NSApp.unhide(nil)
        if window.isMiniaturized { window.deminiaturize(nil) }
        focusCanvas()
    }

    @objc private func quitFromMenu() {
        NSApp.terminate(nil)
    }

    @objc private func restoreNativeSize() {
        guard let canvas, let window else { return }
        if isFullScreen { toggleFullScreen() }
        if canvas.magnified { canvas.resetMagnification() }
        zoom = 1
        fit()
        let scale = window.backingScaleFactor
        let actualW = Int((window.frame.width * scale).rounded())
        let actualH = Int((window.frame.height * scale).rounded())
        let isExactNative = abs(window.frame.width * scale - pixels.width) <= 0.5 &&
            abs(window.frame.height * scale - pixels.height) <= 0.5
        if pixels.width > 0 { zoom = window.frame.width * scale / pixels.width }
        saveFrame()
        if isExactNative {
            toast?.show("已恢复 1:1 原生像素（\(actualW)×\(actualH)）", duration: 1.5)
        } else {
            let percent = Int((zoom * 100).rounded())
            toast?.show("屏幕空间有限，已适配为 \(percent)%（\(actualW)×\(actualH)）", duration: 1.8)
        }
    }

    @objc private func applyZoomPreset(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? Double, !isFullScreen else { return }
        zoom = CGFloat(value)
        fit()
        if let window {
            zoom = window.frame.width * window.backingScaleFactor / max(1, pixels.width)
        }
        saveFrame()
        let percent = Int((zoom * 100).rounded())
        toast?.show("窗口缩放已设为 \(percent)%", duration: 1.4)
    }

    @objc private func snapWindow(_ sender: NSMenuItem) {
        guard let window, !isFullScreen, let pos = sender.representedObject as? WindowSnapPosition,
              let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let frame = snappedFrame(pixels: pixels, currentWidth: window.frame.width, position: pos,
                                 area: screen.visibleFrame, scale: screen.backingScaleFactor)
        window.setFrame(frame, display: true, animate: true)
        zoom = window.frame.width * window.backingScaleFactor / max(1, pixels.width)
        saveFrame()
    }

    @objc private func toggleFullScreen() {
        guard let window, !exitPending else { return }
        canvas?.releaseInput()
        if isFullScreen {
            isFullScreen = false
            canvas?.isFullScreen = false
            syncPresentationOptions()
            applyWindowOptions()
            zoom = savedWindowedZoom
            let screens = NSScreen.screens
            let restoredScreen: NSScreen?
            let preferredCenter: NSPoint
            if let saved = savedWindowedFrame,
               let match = screens.first(where: { $0.visibleFrame.intersects(saved) }) {
                restoredScreen = match
                preferredCenter = NSPoint(x: saved.midX, y: saved.midY)
            } else {
                restoredScreen = window.screen ?? NSScreen.main ?? screens.first
                let area = restoredScreen?.visibleFrame ?? window.frame
                preferredCenter = NSPoint(x: area.midX, y: area.midY)
            }
            if let screen = restoredScreen {
                let frame = fittedFrame(pixels: pixels, zoom: zoom, area: screen.visibleFrame,
                                        scale: screen.backingScaleFactor, center: preferredCenter)
                window.setFrame(frame, display: true)
                if pixels.width > 0 { zoom = window.frame.width * screen.backingScaleFactor / pixels.width }
                saveFrame()
            } else {
                fit()
            }
            toast?.show("已退出全屏", duration: 1.3)
        } else {
            guard let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
            savedPresentationOptions = NSApp.presentationOptions
            savedWindowedFrame = window.frame
            savedWindowedZoom = zoom
            isFullScreen = true
            canvas?.isFullScreen = true
            window.hasShadow = false
            window.level = .normal
            window.setFrame(screen.frame, display: true)
            syncPresentationOptions()
            toast?.show("已进入沉浸全屏（按住 ⌥ 点快捷条退出，或 ⌥+右键打开菜单）", duration: 2.2)
        }
        canvas?.needsLayout = true
        refresh()
    }

    @objc private func toggleMagnification() { canvas?.toggleMagnification() }
    @objc private func chooseDrive() { transfer?.chooseDrive() }

    @objc private func toggleViewOnly() {
        viewOnlyMode.toggle()
        if viewOnlyMode {
            canvas?.releaseInput()
            toast?.show("已开启仅查看模式（键鼠已锁定）", duration: 1.8)
        } else {
            toast?.show("已恢复键鼠控制", duration: 1.4)
        }
        refresh()
    }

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
        guard let window, !isFullScreen else { return }
        defaults.set(window.level != .floating, forKey: "floating")
        applyWindowOptions()
        refresh()
    }

    @objc private func toggleSpaces() {
        guard let window else { return }
        defaults.set(!window.collectionBehavior.contains(.canJoinAllSpaces), forKey: "allSpaces")
        applyWindowOptions()
    }

    // MARK: - Keyboard Mapping, Audio & Appearance Preferences

    @objc private func selectMappingMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = KeyboardMappingMode(rawValue: raw) else { return }
        defaults.set(mode.rawValue, forKey: "keyboardMappingMode")
        canvas?.mappingMode = mode
        updateCloseMenuShortcut()
        toast?.show("键位映射：\(mode.title)", duration: 2.0)
        refresh()
    }

    @objc private func toggleCmdVPastesRemote() {
        let next = !cmdVPastesRemote
        defaults.set(next, forKey: "cmdVPastesRemote")
        canvas?.cmdVPastesRemote = next
        toast?.show(next ? "⌘V 将直接发送 Windows Ctrl+V" : "⌘V 已恢复为发送 Mac 剪贴板", duration: 2.0)
    }

    @objc private func toggleAudioMonitor() {
        guard !exitPending, !shuttingDown else { return }
        let next = !audio.desiredEnabled
        if next {
            updateAudioMutePolicy()
            audio.setVolume(audioVolume)
        }
        audio.setEnabled(next)
        if !next { toast?.show("已关闭 HDMI 音频监听", duration: 1.5) }
    }

    @objc private func toggleAudioOnlyWhenActive() {
        defaults.set(!audioOnlyWhenActive, forKey: "audioOnlyWhenActive")
        updateAudioMutePolicy()
    }

    @objc private func selectAudioVolume(_ sender: NSMenuItem) {
        guard let level = sender.representedObject as? Float else { return }
        defaults.set(level, forKey: "audioVolume")
        audio.setVolume(level)
        toast?.show("HDMI 音频音量：\(Int((level * 100).rounded()))%", duration: 1.4)
    }

    @objc private func selectAudioDevice(_ sender: NSMenuItem) {
        guard !exitPending, !shuttingDown, let id = sender.representedObject as? String else { return }
        updateAudioMutePolicy()
        audio.selectDevice(uniqueID: id.isEmpty ? nil : id)
    }

    @objc private func togglePinnedToolbar() {
        defaults.set(!pinnedToolbar, forKey: "pinnedToolbar")
        updateQuickBarVisibility()
    }

    @objc private func toggleFocusBorder() {
        defaults.set(!showsFocusBorder, forKey: "showsFocusBorder")
        canvas?.showsFocusBorder = showsFocusBorder
    }

    @objc private func toggleWindowShadow() {
        defaults.set(!showsShadow, forKey: "showsShadow")
        applyWindowOptions()
    }

    @objc private func toggleShowLocalCursor() {
        guard let canvas else { return }
        canvas.showLocalCursor.toggle()
        defaults.set(canvas.showLocalCursor, forKey: "showLocalCursor")
    }

    @objc private func toggleMenuBarIcon() {
        defaults.set(!showsMenuBarIcon, forKey: "showsMenuBarIcon")
        applyStatusItemPreference()
    }

    @objc private func copyDiagnostics() {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.4.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let commit = Bundle.main.infoDictionary?["NanoKVMGitCommit"] as? String ?? "dev"
        let ledsText = keyboard.leds.map { "Num=\($0.numLock) Caps=\($0.capsLock) Scroll=\($0.scrollLock)" } ?? "unknown"
        let measuredFPS = metrics.map { String(format: "%.1f", $0.fps) } ?? "—"
        let lines = [
            "NanoKVM PixelWindow \(version) (\(build)) [\(commit)]",
            "Video: \(videoLine) | MeasuredFPS=\(measuredFPS) | ActiveID=\(video.activeDeviceUniqueID ?? "none")",
            "Serial: \(keyboardLine) | Path=\(pairing.path(for: video) ?? "unpaired") | TargetUSB=\(keyboard.targetAttached) | LEDs=\(ledsText)",
            "Audio: \(audioState.summary)",
            "Mode: mapping=\(keyboardMappingMode.rawValue) viewOnly=\(viewOnlyMode) zoom=\(String(format: "%.2f", zoom)) fullScreen=\(isFullScreen) backgroundControl=\(defaults.bool(forKey: "backgroundControl"))"
        ]
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(lines.joined(separator: "\n"), forType: .string)
        toast?.show("已复制诊断信息到剪贴板", duration: 1.8)
    }

    // MARK: - Screenshot, Freeze Frame & Offline Vision OCR

    private var currentSource: VideoSource? {
        guard !exitPending, !shuttingDown, !switchingVideo, capture.liveSignal.whileLive(video, perform: {}) else { return nil }
        return VideoSource(video)
    }

    private func invalidateScreen() {
        screenSession.invalidate()
        canvas?.endRegionSelection()
        canvas?.setFrozenImage(nil)
        toast?.dismiss()
    }

    private func withCurrentFrame(_ handle: @escaping (CGImage?) -> Void) {
        guard let source = currentSource else { return }
        if let image = screenSession.image {
            handle(image)
        } else {
            capture.captureCurrentFrame { [weak self] image in
                guard self?.currentSource == source else { return }
                handle(image)
            }
        }
    }

    @objc private func toggleFreezeFrame() {
        if frozen {
            screenSession.resume()
            canvas?.setFrozenImage(nil)
            refresh()
            toast?.show("已恢复实时画面", duration: 1.4)
            return
        }
        guard let source = currentSource, let request = screenSession.beginFreeze(source) else { return }
        requestFrame(request)
    }

    private func requestFrame(_ request: ScreenSession.FrameRequest) {
        refresh() // Revoke forwarding before waiting for the next sample.
        capture.captureCurrentFrame { [weak self] image in
            guard let self, self.currentSource == request.source,
                  self.screenSession.receive(image, for: request) else { return }
            if let image {
                if request.selection != nil {
                    self.canvas?.beginRegionSelection(frozenImage: image)
                } else {
                    self.canvas?.setFrozenImage(image)
                    self.toast?.show("画面已冻结（暂停转发），再次点击恢复", duration: 2.2)
                }
            } else {
                self.toast?.show("未能获取画面，请确认视频流在线", duration: 2.0)
            }
            self.refresh()
        }
    }

    @objc private func copyNativeScreenshot() {
        guard let source = currentSource else { return }
        let changeCount = NSPasteboard.general.changeCount
        let handleImage: (CGImage?) -> Void = { [weak self] image in
            guard let self else { return }
            guard let image else {
                self.toast?.show("未能抓取当前视频帧", duration: 2.0)
                return
            }
            ScreenTools.copyImageToPasteboardAsync(image, shouldWrite: { [weak self] in
                guard let self else { return false }
                guard self.currentSource == source else { return false }
                guard NSPasteboard.general.changeCount == changeCount else {
                    self.toast?.show("剪贴板已更新，未覆盖")
                    return false
                }
                return true
            }) { [weak self] copied in
                guard let self, !self.exitPending, !self.shuttingDown else { return }
                if copied {
                    self.toast?.show("已复制 \(image.width)×\(image.height) 原生截图到剪贴板", duration: 2.0)
                } else {
                    self.toast?.show("复制截图失败", duration: 2.0)
                }
            }
        }
        withCurrentFrame(handleImage)
    }

    @objc private func saveNativeScreenshot() {
        guard video.isLive else { return }
        let handleImage: (CGImage?) -> Void = { [weak self] image in
            guard let self else { return }
            guard let image else {
                self.toast?.show("未能抓取当前视频帧", duration: 2.0)
                return
            }
            ScreenTools.savePNGAsync(image) { [weak self] result in
                guard let self, !self.exitPending, !self.shuttingDown else { return }
                switch result {
                case .success(let url):
                    self.toast?.show("已保存截图：\(url.lastPathComponent)", duration: 3.5, actionTitle: "在 Finder 显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                case .failure(let error):
                    self.toast?.show("保存截图失败：\(error.localizedDescription)", duration: 3.0)
                }
            }
        }
        withCurrentFrame(handleImage)
    }

    @objc private func openScreenshotsFolder() {
        let dir = ScreenTools.screenshotsDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    private func newOCRRequest() -> ScreenSession.OCRRequest? {
        guard canStartOCR, window?.attachedSheet == nil, let source = currentSource else { return nil }
        toast?.dismiss()
        return screenSession.beginOCR(source, changeCount: NSPasteboard.general.changeCount)
    }

    @objc private func beginRegionOCR() {
        guard let canvas, let request = newOCRRequest() else { return }
        let pending = screenSession.beginSelection(request)
        refresh()
        bringWindowToFront()
        if let pending {
            requestFrame(pending)
        } else if selectingForOCR, let image = screenSession.image {
            canvas.beginRegionSelection(frozenImage: image)
        }
    }

    @objc private func runFullScreenOCR() {
        guard let request = newOCRRequest() else { return }
        toast?.show("正在识别整屏文字…", duration: 4.0)
        withCurrentFrame { [weak self] image in
            guard let self, self.acceptsOCR(request) else { return }
            guard let image else {
                self.toast?.show("未能获取画面用于识字", duration: 2.0)
                return
            }
            self.performOCR(on: image, normalizedRect: nil, request: request)
        }
    }

    private func completeOCRSelection(_ result: RegionSelectionResult) {
        if result == .invalid {
            _ = screenSession.endSelection(cancel: true)
            canvas?.setFrozenImage(screenSession.image)
            refresh()
            toast?.show("所选区域未覆盖视频画面，未执行识字", duration: 2.0)
            return
        }
        guard let (frame, request) = screenSession.endSelection(cancel: false) else { return }
        canvas?.setFrozenImage(screenSession.image)
        refresh()
        guard acceptsOCR(request) else { return }
        let normalizedRect: CGRect?
        switch result {
        case .fullFrame: normalizedRect = nil
        case .region(let rect): normalizedRect = rect
        case .invalid: return
        }
        toast?.show("正在识别所选文字…", duration: 4.0)
        performOCR(on: frame.image, normalizedRect: normalizedRect, request: request)
    }

    private func cancelOCRSelection() {
        guard selectingForOCR else { return }
        _ = screenSession.endSelection(cancel: true)
        canvas?.endRegionSelection()
        canvas?.setFrozenImage(screenSession.image)
        refresh()
        toast?.show("已取消框选识字", duration: 1.2)
    }

    private func acceptsOCR(_ request: ScreenSession.OCRRequest) -> Bool {
        screenSession.accepts(request, video: video, exiting: exitPending || shuttingDown) && currentSource == request.source
    }

    private func performOCR(on image: CGImage, normalizedRect: CGRect?, request: ScreenSession.OCRRequest) {
        ScreenTools.recognizeText(in: image, normalizedCrop: normalizedRect) { [weak self] result in
            guard let self, self.acceptsOCR(request) else { return }
            switch result {
            case .success(let text):
                let view: () -> Void = { [weak self] in
                    guard let self, self.acceptsOCR(request) else { return }
                    self.showOCRPreview(text, request: request)
                }
                let copy = ScreenTools.copyOCR(text, to: .general, ifUnchanged: request.changeCount)
                if copy == .copied {
                    let singleLine = text.replacingOccurrences(of: "\n", with: " ")
                    let preview = singleLine.count > 26 ? String(singleLine.prefix(26)) + "…" : singleLine
                    self.toast?.show("OCR 已复制 \(text.count) 字：\(preview)", duration: 3.8,
                                     actionTitle: "查看全文", action: view)
                } else {
                    let message = copy == .changed ? "OCR 识别完成（剪贴板已更新，未覆盖）" : "OCR 识别完成（无法写入剪贴板）"
                    self.toast?.showOCRResult(message, view: view) { [weak self] in
                        guard let self, self.acceptsOCR(request) else { return }
                        let success = ScreenTools.copyOCR(text, to: .general) == .copied
                        self.toast?.show(success ? "已复制 OCR 结果" : "无法写入剪贴板")
                    }
                }
            case .failure(let error):
                self.toast?.show(error.localizedDescription, duration: 2.4)
            }
        }
    }

    private func showOCRPreview(_ text: String, request: ScreenSession.OCRRequest) {
        guard let window, !exitPending, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "OCR 识别结果"
        alert.informativeText = "共 \(text.count) 个字符，你可以直接核对或再次复制："
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 180))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 456, height: 176))
        tv.isEditable = true
        tv.isRichText = false
        tv.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        tv.string = text
        scroll.documentView = tv
        alert.accessoryView = scroll
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "复制结果")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertSecondButtonReturn, self?.acceptsOCR(request) == true {
                _ = ScreenTools.copyOCR(tv.string, to: .general)
            }
        }
    }

    // MARK: - Quick Send Text & Smart Paste

    private func handleSmartPaste(_ text: String?) {
        guard let text, !text.isEmpty else {
            transfer?.offerClipboard(text)
            return
        }
        let summary = TextTyper.summarize(text)
        if summary.isMultilineASCII && keyboard.ready && video.isLive {
            presentQuickSendText(prefill: text)
        } else {
            transfer?.offerClipboard(text)
        }
    }

    @objc private func openQuickSendText() {
        presentQuickSendText()
    }

    @objc private func openQuickSendPassword() {
        presentQuickSendText(mode: .password)
    }

    private func presentQuickSendText(mode: QuickSendTextPanel.Mode = .text, prefill: String = "") {
        guard let window, let canvas, !exitPending, window.attachedSheet == nil, typing == nil else { return }
        bringWindowToFront()
        canvas.releaseInput()
        let canType = video.isLive && !switchingVideo && pairing.matches(video, activePath: keyboard.activePath) &&
            keyboard.ready && keyboard.targetAttached && !viewOnlyMode && screenSession.pause == nil
        let canUSB = transfer?.canDrop == true
        let captureGen = video.generation
        let portGen = keyboard.generation
        let target = targetSession
        let panel = QuickSendTextPanel(mode: mode, initialText: prefill, canTypeDirect: canType, canSendUSB: canUSB) { [weak self] action in
            guard let self else { return }
            switch action {
            case .cancelled:
                break
            case .sendViaUSB(let text, let legacy):
                DispatchQueue.main.async {
                    guard !self.exitPending, !self.shuttingDown else { return }
                    let mode: ClipboardLineEndingMode = legacy ? .legacyWindowsCRLFWithBOM : .exactUTF8
                    self.transfer?.sendClipboardText(text, mode: mode)
                }
            case .typeASCII(let text, let allowMultiline, let isSecret):
                DispatchQueue.main.async {
                    self.focusCanvas()
                    self.whenReady { owner, current in
                        guard current.generation == portGen, owner.video.generation == captureGen,
                              owner.targetSession == target else {
                            owner.message("连接已变化，未键入文本", "请确认被控机后重试。")
                            return
                        }
                        owner.startTyping(text, allowMultiline: allowMultiline, isSecret: isSecret)
                    }
                }
            }
        }
        window.beginSheet(panel) { [weak panel] _ in panel?.orderOut(nil) }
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
            controller.toast?.show("已发送 \(combo.title)", duration: 1.4)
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
                controller.message("剪贴板没有文本", "请先在 Mac 上复制英文 ASCII 文本。")
                return
            }
            let summary = TextTyper.summarize(text)
            let allowMultiline = summary.isMultilineASCII && !summary.isSingleLineASCII
            if let issue = TextTyper.validate(text, allowMultiline: allowMultiline) {
                controller.message("无法逐字键入", issue.localizedDescription)
                return
            }
            let generation = controller.video.generation
            let target = controller.targetSession
            let alert = NSAlert()
            if allowMultiline {
                alert.messageText = "向被控机逐字键入 \(summary.normalizedByteCount) 个字符（含 \(summary.enterCount) 次 Enter、\(summary.tabCount) 次 Tab）？"
                alert.informativeText = "文本包含换行或制表符，确认后将按实际 Enter / Tab 键送入被控机。请确认输入位置、英文输入法和美式键盘布局；键入时可按 Esc 取消。"
            } else {
                alert.messageText = "向被控机逐字键入 \(text.utf8.count) 个字符？"
                alert.informativeText = "请确认被控机的输入位置、英文输入法和美式键盘布局。键入时可按 Esc 取消。"
            }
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
                    owner.startTyping(text, allowMultiline: allowMultiline)
                }
            }
        }
    }

    @discardableResult
    private func startTyping(_ text: String, allowMultiline: Bool, isSecret: Bool = false,
                             silentCompletion: Bool = false,
                             ledCheckInterval: Int = 1, coalesceShift: Bool = false,
                             mode: TextTypingMode = .ascii,
                             onResult: ((TextTypingResult) -> Void)? = nil) -> String? {
        guard typing == nil, canvas?.routesInput == true else { return nil }
        let total = allowMultiline ? TextTyper.summarize(text).normalizedByteCount : text.unicodeScalars.count
        let jobId = UUID().uuidString.lowercased()
        typingIsSecret = isSecret
        typingSilent = silentCompletion
        typingJobId = jobId
        typingCompletionWaiter = onResult
        typing = TextTypingProgress(confirmedCount: 0, totalCount: total, uncertainInFlight: false)
        lastTypingStatus = AutomationTypingStatus(
            active: true, jobId: jobId, state: "running",
            confirmedCount: 0, totalCount: total, uncertainInFlight: false,
            isSecret: isSecret, error: nil
        )
        refresh()
        serial.startTypingASCII(text, allowMultiline: allowMultiline,
                                ledCheckInterval: ledCheckInterval, coalesceShift: coalesceShift,
                                mode: mode, onProgress: { [weak self] progress in
            guard let self, self.typing != nil else { return }
            self.typing = progress
            self.lastTypingStatus = AutomationTypingStatus(
                active: true, jobId: self.typingJobId, state: "running",
                confirmedCount: progress.confirmedCount, totalCount: progress.totalCount,
                uncertainInFlight: progress.uncertainInFlight, isSecret: self.typingIsSecret, error: nil
            )
            self.refresh()
        }, onComplete: { [weak self] result in
            guard let self else { return }
            let wasSecret = self.typingIsSecret
            let wasSilent = self.typingSilent
            let finishedJobId = self.typingJobId
            let waiter = self.typingCompletionWaiter
            self.typing = nil
            self.typingIsSecret = false
            self.typingSilent = false
            self.typingJobId = nil
            self.typingCompletionWaiter = nil
            self.cancelling = false
            let progress = result.progress
            let stateName: String
            let errText: String?
            switch result {
            case .completed:
                stateName = "completed"
                errText = nil
            case .cancelled:
                stateName = "cancelled"
                errText = "已取消逐字键入。"
            case .failed(_, let reason):
                stateName = "failed"
                errText = reason
            }
            self.lastTypingStatus = AutomationTypingStatus(
                active: false, jobId: finishedJobId, state: stateName,
                confirmedCount: progress.confirmedCount, totalCount: progress.totalCount,
                uncertainInFlight: progress.uncertainInFlight, isSecret: wasSecret, error: errText
            )
            self.refresh()
            waiter?(result)
            if !wasSilent {
                var detail = wasSecret
                    ? "密码键入已停止，请在被控机确认输入框状态。"
                    : "已确认键入 \(progress.confirmedCount) / \(progress.totalCount) 个字符。"
                if !wasSecret && progress.uncertainInFlight { detail += "下一个字符可能已送达，请在被控机核对。" }
                switch result {
                case .completed:
                    self.toast?.show(wasSecret ? "已完成密码键入" : "已完成键入 \(progress.confirmedCount) 个字符", duration: 1.8)
                case .cancelled: self.message("已取消逐字键入", detail)
                case .failed(_, let reason): self.message("逐字键入中止", "\(detail)\n\(reason)")
                }
            }
        })
        return jobId
    }

    @objc fileprivate func cancelTyping() {
        guard typing != nil, !cancelling else { return }
        cancelling = true
        serial.cancelTyping()
    }

    // MARK: - Local Zero-Interrupt Automation Server

    private func currentFrontmostApp() -> AutomationFrontmostApp {
        let app = NSWorkspace.shared.frontmostApplication
        return AutomationFrontmostApp(bundleId: app?.bundleIdentifier, name: app?.localizedName)
    }

    private func currentTypingSnapshot() -> AutomationTypingStatus {
        if let typing {
            return AutomationTypingStatus(
                active: true, jobId: typingJobId, state: cancelling ? "cancelling" : "running",
                confirmedCount: typing.confirmedCount, totalCount: typing.totalCount,
                uncertainInFlight: typing.uncertainInFlight, isSecret: typingIsSecret, error: nil
            )
        }
        if let lastTypingStatus { return lastTypingStatus }
        return AutomationTypingStatus(
            active: false, jobId: nil, state: "idle",
            confirmedCount: 0, totalCount: 0, uncertainInFlight: false,
            isSecret: false, error: nil
        )
    }

    private func isMacScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool, locked { return true }
        if let onConsole = dict["kCGSSessionOnConsoleKey"] as? Bool, !onConsole { return true }
        return false
    }

    private func buildStatusResponse(ok: Bool = true, error: String? = nil) -> AutomationResponse {
        let info = Bundle.main.infoDictionary
        let routing: String
        if let window, let canvas {
            routing = route(window: window, canvas: canvas).statusSummary
        } else {
            routing = "窗口未初始化"
        }
        let now = DispatchTime.now().uptimeNanoseconds
        let liveTelemetry = capture.telemetry()
        let locked = isMacScreenLocked()
        let visible = window?.isVisible == true && window?.isMiniaturized == false && !NSApp.isHidden
        var res = AutomationResponse(ok: ok, error: error)
        res.version = info?["CFBundleShortVersionString"] as? String
        res.build = info?["CFBundleVersion"] as? String
        res.commit = info?["NanoKVMGitCommit"] as? String
        res.routingState = routing
        res.videoLive = video.isLive
        res.videoWidth = Int(pixels.width)
        res.videoHeight = Int(pixels.height)
        res.videoMetrics = metrics?.summary
        res.measuredFPS = liveTelemetry.measuredFPS
        res.lastFrameAgeMs = liveTelemetry.lastFrameAgeMs
        res.macScreenLocked = locked
        res.windowVisible = visible
        res.serialPhase = "\(keyboard.phase)"
        res.serialPath = pairing.path(for: video) ?? keyboard.activePath
        res.targetAttached = keyboard.targetAttached
        res.capsLock = keyboard.leds?.capsLock
        res.numLock = keyboard.leds?.numLock
        res.backgroundControl = defaults.bool(forKey: "backgroundControl")
        res.viewOnly = viewOnlyMode
        res.frozen = frozen
        res.magnification = Double(canvas?.magnificationScale ?? 1.0)
        res.mappingMode = keyboardMappingMode.rawValue
        res.suppressedBackgroundWinClicks = canvas?.suppressedBackgroundWinClickCount ?? 0
        res.suppressedBackgroundSoloWinTaps = canvas?.suppressedSoloCommandTapCount ?? 0
        if lastManualInputNs > 0 && now >= lastManualInputNs {
            res.lastManualInputAgeMs = Int((now - lastManualInputNs) / 1_000_000)
        }
        if lastAutomationNs > 0 && now >= lastAutomationNs {
            res.lastAutomationAgeMs = Int((now - lastAutomationNs) / 1_000_000)
        }
        res.mouseActionInFlight = mouseActionInFlight
        res.lastMousePx = AutomationProtocol.pixelPoint(
            for: serial.lastPointer, videoWidth: Int(pixels.width), videoHeight: Int(pixels.height)
        )
        res.frontmostApp = currentFrontmostApp()
        res.typing = currentTypingSnapshot()
        if let usb = transfer?.cachedAutomationStatus {
            res.usb = usb
        }
        return res
    }

    private func captureFrameForAutomation(
        minTimestampNs: UInt64 = 0,
        maxCacheAgeMs: Int = 0,
        timeoutSeconds: TimeInterval = 1.8,
        retryOnSameDeviceReconnect: Bool = true,
        completion: @escaping @MainActor (Result<CGImage, AutomationValidationError>) -> Void
    ) {
        if minTimestampNs == 0, let frozenImage = screenSession.image {
            completion(.success(frozenImage))
            return
        }
        guard let source = currentSource else {
            completion(.failure(AutomationValidationError("视频流离线或正在重连，无法获取画面（可稍后重试或调用 wait-ready）。")))
            return
        }
        capture.captureCurrentFrame(
            timeoutSeconds: timeoutSeconds,
            minTimestampNs: minTimestampNs,
            maxCacheAgeMs: maxCacheAgeMs,
            allowCacheFallback: minTimestampNs == 0
        ) { [weak self] image in
            guard let self else {
                completion(.failure(AutomationValidationError("应用已退出。")))
                return
            }
            if let image {
                if let nowSource = self.currentSource, nowSource.deviceID != source.deviceID {
                    completion(.failure(AutomationValidationError("视频设备已切换，已放弃旧帧。")))
                    return
                }
                completion(.success(image))
                return
            }
            // Distinguish physical device switch vs transient same-device reconnect vs timeout.
            if let nowSource = self.currentSource {
                if nowSource.deviceID != source.deviceID {
                    completion(.failure(AutomationValidationError("视频设备已切换，已放弃旧帧。")))
                    return
                }
                if nowSource.videoGeneration != source.videoGeneration && retryOnSameDeviceReconnect {
                    self.captureFrameForAutomation(
                        minTimestampNs: minTimestampNs, maxCacheAgeMs: 0,
                        timeoutSeconds: timeoutSeconds, retryOnSameDeviceReconnect: false,
                        completion: completion
                    )
                    return
                }
                completion(.failure(AutomationValidationError("未能抓取当前视频帧（采集流瞬时抖动或超时，请重试）。")))
            } else {
                completion(.failure(AutomationValidationError("视频流短暂中断，正在自动重连（可稍后重试或调用 wait-ready）。")))
            }
        }
    }

    private func executeObservationOnFrame(
        image: CGImage,
        observation: AutomationPostObservation,
        allowWhenLocked: Bool,
        completion: @escaping @MainActor (_ ok: Bool, _ error: String?, _ decorate: @escaping (inout AutomationResponse) -> Void) -> Void
    ) {
        let isBlack = ScreenTools.isBlackFrame(image)
        if isBlack && isMacScreenLocked() && !allowWhenLocked {
            completion(false, "本机 Mac 处于锁屏状态，采集画面为纯黑帧（解锁后重试，或显式传 --allow-locked）。") { res in
                res.videoWidth = image.width
                res.videoHeight = image.height
                res.frameBlack = true
            }
            return
        }
        let cropRect: CGRect?
        if let region = observation.region {
            switch region.resolveNormalizedRect(videoWidth: image.width, videoHeight: image.height) {
            case .success(let rect): cropRect = rect
            case .failure(let err):
                completion(false, err.message) { res in
                    res.videoWidth = image.width
                    res.videoHeight = image.height
                    res.frameBlack = isBlack
                }
                return
            }
        } else {
            cropRect = nil
        }

        var pending = (observation.screenshotPath != nil ? 1 : 0) + (observation.runOCR ? 1 : 0)
        var savedInfo: SavedImageInfo?
        var ocrText: String?
        var ocrLines: [String]?
        var ocrItems: [AutomationOCRItem]?
        var ocrEmpty: Bool?
        var errors: [String] = []

        @MainActor func maybeFinish() {
            pending -= 1
            guard pending == 0 else { return }
            let ok = errors.isEmpty
            let err = errors.isEmpty ? nil : errors.joined(separator: "；")
            completion(ok, err) { res in
                res.videoWidth = image.width
                res.videoHeight = image.height
                res.frameBlack = isBlack
                if let savedInfo {
                    res.outputPath = savedInfo.url.path
                    res.outputWidth = savedInfo.width
                    res.outputHeight = savedInfo.height
                    res.outputFormat = savedInfo.format.rawValue
                }
                if let ocrText {
                    res.text = ocrText
                    res.lines = ocrLines
                    res.empty = ocrEmpty
                    if observation.includeBoxes {
                        res.items = ocrItems ?? []
                    }
                }
            }
        }

        if let shotPath = observation.screenshotPath {
            let targetImage: CGImage? = cropRect.map { ScreenTools.crop(image, normalizedRect: $0) } ?? image
            if let targetImage {
                let outURL = URL(fileURLWithPath: shotPath)
                ScreenTools.saveImageAsync(
                    targetImage, toExactURL: outURL,
                    format: observation.imageFormat,
                    quality: observation.imageQuality,
                    maxDimension: observation.maxDim
                ) { result in
                    switch result {
                    case .success(let info): savedInfo = info
                    case .failure(let error): errors.append("后置截图失败：\(error.localizedDescription)")
                    }
                    maybeFinish()
                }
            } else {
                errors.append(ScreenToolsError.emptySelection.localizedDescription)
                maybeFinish()
            }
        }

        if observation.runOCR {
            ScreenTools.recognizeTextDetailed(in: image, normalizedCrop: cropRect, level: observation.ocrLevel) { result in
                switch result {
                case .success(let detailed):
                    ocrText = detailed.text
                    ocrLines = detailed.lines
                    ocrEmpty = false
                    if observation.includeBoxes { ocrItems = detailed.items }
                case .failure(let error):
                    if let toolErr = error as? ScreenToolsError, toolErr == .noTextFound {
                        ocrText = ""
                        ocrLines = []
                        ocrEmpty = true
                        if observation.includeBoxes { ocrItems = [] }
                    } else {
                        errors.append("后置 OCR 失败：\(error.localizedDescription)")
                    }
                }
                maybeFinish()
            }
        }
    }

    private func executeAutomationMouseSteps(
        _ steps: [AutomationHIDStep],
        onComplete: @escaping @MainActor (String?) -> Void
    ) {
        guard !mouseActionInFlight else {
            onComplete("已有鼠标自动化动作正在执行，请稍后重试。")
            return
        }
        refresh()
        guard let canvas, canvas.routesInput else {
            onComplete("当前不允许键鼠转发（\(buildStatusResponse().routingState ?? "未就绪")）。")
            return
        }
        let startVideoGen = video.generation
        let startPortGen = keyboard.generation
        let startTarget = targetSession
        mouseActionInFlight = true
        var buttonPressed = false
        var modifiersHeld = false
        var pendingWork: DispatchWorkItem?
        var finished = false

        func finish(_ error: String?) {
            guard !finished else { return }
            finished = true
            pendingWork?.cancel()
            pendingWork = nil
            activeMouseCancel = nil
            mouseActionInFlight = false
            if error != nil && (buttonPressed || modifiersHeld) {
                serial.resetInput()
                buttonPressed = false
                modifiersHeld = false
            }
            onComplete(error)
        }

        activeMouseCancel = { [weak self] in
            guard let self else { finish("应用已退出。"); return }
            finish("鼠标动作已中断（\(self.buildStatusResponse().routingState ?? "状态变更")），已释放按键与修饰键。")
        }

        func runStep(_ index: Int) {
            guard !finished else { return }
            if index >= steps.count {
                // Guarantee neutral state even if caller passed a custom sequence.
                if buttonPressed || modifiersHeld {
                    serial.resetInput()
                    buttonPressed = false
                    modifiersHeld = false
                }
                finish(nil)
                return
            }
            refresh()
            guard !exitPending, !shuttingDown,
                  self.canvas?.routesInput == true,
                  video.generation == startVideoGen,
                  keyboard.generation == startPortGen,
                  targetSession == startTarget else {
                finish("键鼠转发状态已变更（\(buildStatusResponse().routingState ?? "已中断")），已自动释放鼠标按键与修饰键。")
                return
            }
            switch steps[index] {
            case .keyboard(let report):
                modifiersHeld = report.modifiers != 0 || !report.keys.isEmpty
                serial.keyboard(report.modifiers, report.keys)
                runStep(index + 1)
            case .mouse(let report, let motion):
                buttonPressed = report.buttons != 0
                serial.sendMouseReport(report, motion: motion)
                runStep(index + 1)
            case .delayMs(let ms):
                if ms <= 0 {
                    runStep(index + 1)
                } else {
                    let work = DispatchWorkItem { [weak self] in
                        guard self != nil else { finish("应用已退出。"); return }
                        runStep(index + 1)
                    }
                    pendingWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms), execute: work)
                }
            }
        }

        runStep(0)
    }

    private func finishWithPostObservation(
        _ observation: AutomationPostObservation,
        frontBefore: AutomationFrontmostApp,
        startTime: UInt64,
        actionCompletedNs: UInt64,
        allowWhenLocked: Bool = false,
        configure: @escaping @MainActor (inout AutomationResponse) -> Void = { _ in },
        reply: @escaping @Sendable (AutomationResponse) -> Void
    ) {
        func sendFinal(_ ok: Bool, error: String? = nil, decorate: (inout AutomationResponse) -> Void = { _ in }) {
            var res = buildStatusResponse(ok: ok, error: error)
            configure(&res)
            decorate(&res)
            res.elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
            res.frontmostAppBefore = frontBefore
            res.frontmostAppAfter = currentFrontmostApp()
            reply(res)
        }

        guard observation.hasAny else {
            sendFinal(true)
            return
        }

        let performObservation: @MainActor () -> Void = { [weak self] in
            guard let self else {
                reply(AutomationResponse(ok: false, error: "应用已退出。"))
                return
            }
            guard !self.exitPending, !self.shuttingDown else {
                reply(AutomationResponse(ok: false, error: "NanoKVM 正在退出。"))
                return
            }
            guard observation.needsFrame else {
                sendFinal(true)
                return
            }
            // Wait for a fresh frame captured strictly after the action finished (1.8s timeout).
            self.captureFrameForAutomation(minTimestampNs: actionCompletedNs, maxCacheAgeMs: 0, timeoutSeconds: 1.8) { result in
                switch result {
                case .success(let image):
                    self.executeObservationOnFrame(image: image, observation: observation, allowWhenLocked: allowWhenLocked) { ok, err, decorate in
                        sendFinal(ok, error: err, decorate: decorate)
                    }
                case .failure(let err):
                    sendFinal(false, error: "动作已执行，但\(err.message)")
                }
            }
        }

        if observation.delayMs > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(observation.delayMs)) {
                MainActor.assumeIsolated { performObservation() }
            }
        } else {
            performObservation()
        }
    }

    private func checkLockScreenGuard(for request: AutomationRequest) -> String? {
        guard isMacScreenLocked(), request.allowWhenLocked != true else { return nil }
        return "本机 Mac 处于锁屏状态，视频画面不可用，已阻止盲操作（请解锁 Mac 后重试，或显式传 --allow-locked）。"
    }

    private func handleVisualWait(
        request: AutomationRequest,
        modeStable: Bool,
        observation: AutomationPostObservation,
        frontBefore: AutomationFrontmostApp,
        startTime: UInt64,
        reply: @escaping @Sendable (AutomationResponse) -> Void
    ) {
        let timeoutMs = request.timeoutMs ?? AutomationProtocol.defaultWaitTimeoutMs
        let pollMs = request.pollMs ?? AutomationProtocol.defaultPollMs
        let stableMs = request.stableMs ?? AutomationProtocol.defaultStableMs
        let threshold = request.threshold ?? AutomationProtocol.defaultDiffThreshold
        let allowLocked = request.allowWhenLocked == true
        let deadlineNs = startTime + UInt64(timeoutMs) * 1_000_000

        func replyWait(_ ok: Bool, error: String? = nil, changed: Bool? = nil, stable: Bool? = nil,
                       diffScore: Double? = nil, finalImage: CGImage? = nil) {
            let decorateBase: @MainActor (inout AutomationResponse) -> Void = { res in
                res.changed = changed
                res.stable = stable
                res.diffScore = diffScore
            }
            if ok, observation.needsFrame, let finalImage {
                self.executeObservationOnFrame(image: finalImage, observation: observation, allowWhenLocked: allowLocked) { obsOK, obsErr, obsDecorate in
                    var res = self.buildStatusResponse(ok: obsOK, error: obsErr)
                    decorateBase(&res)
                    obsDecorate(&res)
                    res.elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                }
            } else {
                var res = self.buildStatusResponse(ok: ok, error: error)
                decorateBase(&res)
                res.elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                res.frontmostAppBefore = frontBefore
                res.frontmostAppAfter = self.currentFrontmostApp()
                reply(res)
            }
        }

        if let lockErr = checkLockScreenGuard(for: request) {
            replyWait(false, error: lockErr)
            return
        }

        captureFrameForAutomation(minTimestampNs: 0, maxCacheAgeMs: 120, timeoutSeconds: 1.8) { [weak self] initialResult in
            guard let self else { reply(AutomationResponse(ok: false, error: "应用已退出。")); return }
            let baseImage: CGImage
            switch initialResult {
            case .success(let img): baseImage = img
            case .failure(let err):
                replyWait(false, error: err.message)
                return
            }
            let cropRect: CGRect?
            if let region = request.region {
                switch region.resolveNormalizedRect(videoWidth: baseImage.width, videoHeight: baseImage.height) {
                case .success(let rect): cropRect = rect
                case .failure(let err):
                    replyWait(false, error: err.message)
                    return
                }
            } else {
                cropRect = nil
            }
            guard var referenceFP = ScreenTools.frameFingerprint(baseImage, normalizedCrop: cropRect) else {
                replyWait(false, error: "无法计算画面采样指纹。")
                return
            }
            var stableSinceNs = DispatchTime.now().uptimeNanoseconds
            var lastScore: Double = 0

            @MainActor func scheduleNextPoll() {
                let now = DispatchTime.now().uptimeNanoseconds
                if self.exitPending || self.shuttingDown {
                    replyWait(false, error: "NanoKVM 正在退出。")
                    return
                }
                if now >= deadlineNs {
                    let msg = modeStable ? "等待画面稳定超时（\(timeoutMs)ms）。" : "等待画面变化超时（\(timeoutMs)ms）。"
                    replyWait(false, error: msg, changed: modeStable ? nil : false, stable: modeStable ? false : nil, diffScore: lastScore)
                    return
                }
                let remainingMs = Int((deadlineNs - now) / 1_000_000)
                let delayMs = min(pollMs, max(10, remainingMs))
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { reply(AutomationResponse(ok: false, error: "应用已退出。")); return }
                        if self.exitPending || self.shuttingDown {
                            replyWait(false, error: "NanoKVM 正在退出。")
                            return
                        }
                        let captureTs = DispatchTime.now().uptimeNanoseconds
                        self.captureFrameForAutomation(minTimestampNs: captureTs, maxCacheAgeMs: 0, timeoutSeconds: 1.0) { sampleResult in
                            let checkNow = DispatchTime.now().uptimeNanoseconds
                            guard case .success(let img) = sampleResult,
                                  let fp = ScreenTools.frameFingerprint(img, normalizedCrop: cropRect) else {
                                scheduleNextPoll()
                                return
                            }
                            let cmp = ScreenTools.framesDiffer(referenceFP, fp, threshold: threshold)
                            lastScore = cmp.diffScore
                            if !modeStable {
                                if cmp.differ {
                                    replyWait(true, changed: true, diffScore: cmp.diffScore, finalImage: img)
                                } else {
                                    scheduleNextPoll()
                                }
                            } else {
                                if cmp.differ {
                                    referenceFP = fp
                                    stableSinceNs = checkNow
                                    scheduleNextPoll()
                                } else if checkNow >= stableSinceNs && (checkNow - stableSinceNs) >= UInt64(stableMs) * 1_000_000 {
                                    replyWait(true, stable: true, diffScore: cmp.diffScore, finalImage: img)
                                } else {
                                    scheduleNextPoll()
                                }
                            }
                        }
                    }
                }
            }
            scheduleNextPoll()
        }
    }

    private func handleBatchRequest(
        request: AutomationRequest,
        frontBefore: AutomationFrontmostApp,
        startTime: UInt64,
        reply: @escaping @Sendable (AutomationResponse) -> Void
    ) {
        guard let steps = request.batchSteps, !steps.isEmpty else {
            reply(AutomationResponse(ok: false, error: "batch 缺少步骤列表。"))
            return
        }
        guard steps.count <= AutomationProtocol.maxBatchSteps else {
            reply(AutomationResponse(ok: false, error: "batch 步骤数不能超过 \(AutomationProtocol.maxBatchSteps)。"))
            return
        }
        let stopOnError = request.stopOnError ?? true
        let inheritedAllowLocked = request.allowWhenLocked == true
        var results: [AutomationBatchStepResult] = []
        var lastResponse: AutomationResponse?

        @MainActor func finishBatch(allOK: Bool, error: String?) {
            var res = self.buildStatusResponse(ok: allOK, error: error)
            res.steps = results
            if let last = lastResponse {
                if let p = last.outputPath {
                    res.outputPath = p
                    res.outputWidth = last.outputWidth
                    res.outputHeight = last.outputHeight
                    res.outputFormat = last.outputFormat
                }
                if let t = last.text {
                    res.text = t
                    res.lines = last.lines
                    res.items = last.items
                    res.empty = last.empty
                }
                if let b = last.frameBlack { res.frameBlack = b }
                if let c = last.changed { res.changed = c }
                if let s = last.stable { res.stable = s }
                if let d = last.diffScore { res.diffScore = d }
                if let hx = last.hidX { res.hidX = hx; res.hidY = last.hidY }
            }
            res.elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
            res.frontmostAppBefore = frontBefore
            res.frontmostAppAfter = self.currentFrontmostApp()
            reply(res)
        }

        @MainActor func runNext(_ index: Int) {
            if self.exitPending || self.shuttingDown {
                finishBatch(allOK: false, error: "NanoKVM 正在退出。")
                return
            }
            if index >= steps.count {
                let failed = results.first { !$0.ok }
                finishBatch(allOK: failed == nil, error: failed?.error)
                return
            }
            let step = steps[index]
            let stepStart = DispatchTime.now().uptimeNanoseconds
            if step.command == "sleep" || step.command == "delay" {
                let ms = max(0, min(AutomationProtocol.maxAfterDelayMs, step.ms ?? step.afterDelayMs ?? 150))
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) {
                    MainActor.assumeIsolated {
                        let elapsed = Int((DispatchTime.now().uptimeNanoseconds - stepStart) / 1_000_000)
                        results.append(AutomationBatchStepResult(
                            index: index, command: step.command, ok: true, error: nil, elapsedMs: elapsed
                        ))
                        runNext(index + 1)
                    }
                }
                return
            }
            if step.command == "batch" || step.command == "run" {
                let err = "batch 第 \(index + 1) 步禁止嵌套 batch/run。"
                results.append(AutomationBatchStepResult(index: index, command: step.command, ok: false, error: err, elapsedMs: 0))
                finishBatch(allOK: false, error: err)
                return
            }
            let subReq = step.toAutomationRequest(inheritedAllowLocked: inheritedAllowLocked)
            self.handleAutomationRequest(subReq) { stepRes in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        let elapsed = Int((DispatchTime.now().uptimeNanoseconds - stepStart) / 1_000_000)
                        lastResponse = stepRes
                        results.append(AutomationBatchStepResult(
                            index: index,
                            command: step.command,
                            ok: stepRes.ok,
                            error: stepRes.error,
                            elapsedMs: elapsed,
                            outputPath: stepRes.outputPath,
                            text: stepRes.text,
                            changed: stepRes.changed,
                            stable: stepRes.stable
                        ))
                        if !stepRes.ok && stopOnError {
                            finishBatch(allOK: false, error: "batch 第 \(index + 1) 步（\(step.command)）失败：\(stepRes.error ?? "未知错误")")
                        } else {
                            runNext(index + 1)
                        }
                    }
                }
            }
        }

        runNext(0)
    }

    /// Automation entry point for `nanokvm-ctl`. Never activates the app,
    /// never opens sheets/menus, and never touches the user's clipboard.
    func handleAutomationRequest(_ request: AutomationRequest, reply: @escaping @Sendable (AutomationResponse) -> Void) {
        guard !exitPending, !shuttingDown else {
            reply(AutomationResponse(ok: false, error: "NanoKVM 正在退出。"))
            return
        }
        let frontBefore = currentFrontmostApp()
        let startTime = DispatchTime.now().uptimeNanoseconds
        if AutomationProtocol.interactiveCommands.contains(request.command) || request.command == "type-secret" {
            lastAutomationNs = startTime
        }

        let observation: AutomationPostObservation
        switch AutomationProtocol.resolvePostObservation(for: request) {
        case .success(let obs):
            observation = obs
        case .failure(let err):
            reply(AutomationResponse(ok: false, error: err.message))
            return
        }

        switch request.command {
        case "status":
            reply(buildStatusResponse())

        case "wait-ready":
            let timeoutMs = request.timeoutMs ?? AutomationProtocol.defaultWaitTimeoutMs
            let allowLocked = request.allowWhenLocked == true
            let deadlineNs = startTime + UInt64(timeoutMs) * 1_000_000
            @MainActor func checkReady() {
                if self.exitPending || self.shuttingDown {
                    reply(AutomationResponse(ok: false, error: "NanoKVM 正在退出。"))
                    return
                }
                self.refresh()
                let lockedBlocked = !allowLocked && self.isMacScreenLocked()
                if self.video.isLive && self.keyboard.ready && self.canvas?.routesInput == true && !lockedBlocked {
                    var res = self.buildStatusResponse(ok: true)
                    res.elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                    return
                }
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= deadlineNs {
                    let reason = lockedBlocked
                        ? "等待就绪超时：本机 Mac 处于锁屏状态。"
                        : "等待就绪超时（\(timeoutMs)ms）：当前状态为「\(self.buildStatusResponse().routingState ?? "未就绪")」。"
                    var res = self.buildStatusResponse(ok: false, error: reason)
                    res.elapsedMs = Int((now - startTime) / 1_000_000)
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) {
                    MainActor.assumeIsolated { checkReady() }
                }
            }
            checkReady()

        case "wait-change":
            handleVisualWait(request: request, modeStable: false, observation: observation,
                             frontBefore: frontBefore, startTime: startTime, reply: reply)

        case "wait-stable":
            handleVisualWait(request: request, modeStable: true, observation: observation,
                             frontBefore: frontBefore, startTime: startTime, reply: reply)

        case "batch", "run":
            handleBatchRequest(request: request, frontBefore: frontBefore, startTime: startTime, reply: reply)

        case "cancel-typing":
            if typing == nil {
                var res = buildStatusResponse(ok: true)
                res.frontmostAppBefore = frontBefore
                res.frontmostAppAfter = currentFrontmostApp()
                reply(res)
                return
            }
            cancelTyping()
            var res = buildStatusResponse(ok: true)
            res.frontmostAppBefore = frontBefore
            res.frontmostAppAfter = currentFrontmostApp()
            reply(res)

        case "move":
            if let lockErr = checkLockScreenGuard(for: request) {
                reply(buildStatusResponse(ok: false, error: lockErr))
                return
            }
            guard let x = request.x, let y = request.y else {
                reply(AutomationResponse(ok: false, error: "move 缺少 --x 或 --y 坐标。"))
                return
            }
            refresh()
            guard let canvas, canvas.routesInput else {
                reply(buildStatusResponse(ok: false, error: "当前不允许键鼠转发（\(buildStatusResponse().routingState ?? "未就绪")）。"))
                return
            }
            let point: AutomationMousePoint
            switch AutomationProtocol.resolveMouseCoordinate(
                x: x, y: y, normalized: request.normalized == true,
                videoWidth: Int(pixels.width), videoHeight: Int(pixels.height)
            ) {
            case .success(let p): point = p
            case .failure(let err):
                reply(buildStatusResponse(ok: false, error: err.message))
                return
            }
            let steps = AutomationProtocol.buildMoveSteps(to: point)
            executeAutomationMouseSteps(steps) { [weak self] error in
                guard let self else { reply(AutomationResponse(ok: false, error: "应用已退出。")); return }
                if let error {
                    var res = self.buildStatusResponse(ok: false, error: error)
                    res.elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                    return
                }
                let doneNs = DispatchTime.now().uptimeNanoseconds
                self.finishWithPostObservation(observation, frontBefore: frontBefore, startTime: startTime,
                                               actionCompletedNs: doneNs, allowWhenLocked: request.allowWhenLocked == true,
                                               configure: { res in
                    res.hidX = Int(point.hidX)
                    res.hidY = Int(point.hidY)
                }, reply: reply)
            }

        case "click", "double-click", "right-click":
            if let lockErr = checkLockScreenGuard(for: request) {
                reply(buildStatusResponse(ok: false, error: lockErr))
                return
            }
            guard let x = request.x, let y = request.y else {
                reply(AutomationResponse(ok: false, error: "\(request.command) 缺少 --x 或 --y 坐标。"))
                return
            }
            let defaultButton: AutomationMouseButton = request.command == "right-click" ? .right : .left
            let button: AutomationMouseButton
            if let rawBtn = request.button {
                guard let parsed = AutomationMouseButton.parse(rawBtn) else {
                    reply(AutomationResponse(ok: false, error: "无效的鼠标按键：\(rawBtn)（仅支持 left、right、middle）。"))
                    return
                }
                button = parsed
            } else {
                button = defaultButton
            }
            let count = request.count ?? (request.command == "double-click" ? 2 : 1)
            let mods: HIDModifiers
            switch AutomationProtocol.parseMouseModifiers(request.modifiers ?? []) {
            case .success(let parsed): mods = parsed
            case .failure(let err):
                reply(AutomationResponse(ok: false, error: err.message))
                return
            }
            refresh()
            guard let canvas, canvas.routesInput else {
                reply(buildStatusResponse(ok: false, error: "当前不允许键鼠转发（\(buildStatusResponse().routingState ?? "未就绪")）。"))
                return
            }
            let point: AutomationMousePoint
            switch AutomationProtocol.resolveMouseCoordinate(
                x: x, y: y, normalized: request.normalized == true,
                videoWidth: Int(pixels.width), videoHeight: Int(pixels.height)
            ) {
            case .success(let p): point = p
            case .failure(let err):
                reply(buildStatusResponse(ok: false, error: err.message))
                return
            }
            let steps: [AutomationHIDStep]
            switch AutomationProtocol.buildClickSteps(at: point, button: button, count: count, modifiers: mods) {
            case .success(let built): steps = built
            case .failure(let err):
                reply(AutomationResponse(ok: false, error: err.message))
                return
            }
            executeAutomationMouseSteps(steps) { [weak self] error in
                guard let self else { reply(AutomationResponse(ok: false, error: "应用已退出。")); return }
                if let error {
                    var res = self.buildStatusResponse(ok: false, error: error)
                    res.elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                    return
                }
                let doneNs = DispatchTime.now().uptimeNanoseconds
                self.finishWithPostObservation(observation, frontBefore: frontBefore, startTime: startTime,
                                               actionCompletedNs: doneNs, allowWhenLocked: request.allowWhenLocked == true,
                                               configure: { res in
                    res.hidX = Int(point.hidX)
                    res.hidY = Int(point.hidY)
                }, reply: reply)
            }

        case "drag":
            if let lockErr = checkLockScreenGuard(for: request) {
                reply(buildStatusResponse(ok: false, error: lockErr))
                return
            }
            guard let fromX = request.fromX, let fromY = request.fromY,
                  let toX = request.toX, let toY = request.toY else {
                reply(AutomationResponse(ok: false, error: "drag 缺少起点或终点坐标。"))
                return
            }
            let button: AutomationMouseButton
            if let rawBtn = request.button {
                guard let parsed = AutomationMouseButton.parse(rawBtn) else {
                    reply(AutomationResponse(ok: false, error: "无效的鼠标按键：\(rawBtn)（drag 仅支持 left 或 right）。"))
                    return
                }
                button = parsed
            } else {
                button = .left
            }
            refresh()
            guard let canvas, canvas.routesInput else {
                reply(buildStatusResponse(ok: false, error: "当前不允许键鼠转发（\(buildStatusResponse().routingState ?? "未就绪")）。"))
                return
            }
            let norm = request.normalized == true
            let w = Int(pixels.width), h = Int(pixels.height)
            let fromPoint: AutomationMousePoint
            switch AutomationProtocol.resolveMouseCoordinate(x: fromX, y: fromY, normalized: norm, videoWidth: w, videoHeight: h) {
            case .success(let p): fromPoint = p
            case .failure(let err):
                reply(buildStatusResponse(ok: false, error: "起点\(err.message)"))
                return
            }
            let toPoint: AutomationMousePoint
            switch AutomationProtocol.resolveMouseCoordinate(x: toX, y: toY, normalized: norm, videoWidth: w, videoHeight: h) {
            case .success(let p): toPoint = p
            case .failure(let err):
                reply(buildStatusResponse(ok: false, error: "终点\(err.message)"))
                return
            }
            let steps: [AutomationHIDStep]
            switch AutomationProtocol.buildDragSteps(
                from: fromPoint, to: toPoint, button: button,
                steps: request.steps ?? AutomationProtocol.defaultDragSteps,
                durationMs: request.durationMs ?? AutomationProtocol.defaultDragDurationMs
            ) {
            case .success(let built): steps = built
            case .failure(let err):
                reply(AutomationResponse(ok: false, error: err.message))
                return
            }
            executeAutomationMouseSteps(steps) { [weak self] error in
                guard let self else { reply(AutomationResponse(ok: false, error: "应用已退出。")); return }
                if let error {
                    var res = self.buildStatusResponse(ok: false, error: error)
                    res.elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                    return
                }
                let doneNs = DispatchTime.now().uptimeNanoseconds
                self.finishWithPostObservation(observation, frontBefore: frontBefore, startTime: startTime,
                                               actionCompletedNs: doneNs, allowWhenLocked: request.allowWhenLocked == true,
                                               configure: { res in
                    res.hidX = Int(toPoint.hidX)
                    res.hidY = Int(toPoint.hidY)
                }, reply: reply)
            }

        case "scroll":
            if let lockErr = checkLockScreenGuard(for: request) {
                reply(buildStatusResponse(ok: false, error: lockErr))
                return
            }
            guard let delta = request.delta else {
                reply(AutomationResponse(ok: false, error: "scroll 缺少 --delta 参数。"))
                return
            }
            if (request.x == nil) != (request.y == nil) {
                reply(AutomationResponse(ok: false, error: "scroll 的 --x 与 --y 必须同时提供或同时省略。"))
                return
            }
            refresh()
            guard let canvas, canvas.routesInput else {
                reply(buildStatusResponse(ok: false, error: "当前不允许键鼠转发（\(buildStatusResponse().routingState ?? "未就绪")）。"))
                return
            }
            let targetPoint: AutomationMousePoint
            let moveFirst: Bool
            if let x = request.x, let y = request.y {
                switch AutomationProtocol.resolveMouseCoordinate(
                    x: x, y: y, normalized: request.normalized == true,
                    videoWidth: Int(pixels.width), videoHeight: Int(pixels.height)
                ) {
                case .success(let p): targetPoint = p
                case .failure(let err):
                    reply(buildStatusResponse(ok: false, error: err.message))
                    return
                }
                moveFirst = true
            } else {
                let current = serial.lastPointer
                targetPoint = AutomationMousePoint(
                    normX: Double(current.x) / 4095.0,
                    normY: Double(current.y) / 4095.0,
                    hidX: current.x,
                    hidY: current.y
                )
                moveFirst = false
            }
            let steps: [AutomationHIDStep]
            switch AutomationProtocol.buildScrollSteps(
                at: targetPoint, moveFirst: moveFirst,
                delta: delta, repeatCount: request.repeatCount ?? 1
            ) {
            case .success(let built): steps = built
            case .failure(let err):
                reply(AutomationResponse(ok: false, error: err.message))
                return
            }
            executeAutomationMouseSteps(steps) { [weak self] error in
                guard let self else { reply(AutomationResponse(ok: false, error: "应用已退出。")); return }
                if let error {
                    var res = self.buildStatusResponse(ok: false, error: error)
                    res.elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                    return
                }
                let doneNs = DispatchTime.now().uptimeNanoseconds
                self.finishWithPostObservation(observation, frontBefore: frontBefore, startTime: startTime,
                                               actionCompletedNs: doneNs, allowWhenLocked: request.allowWhenLocked == true,
                                               configure: { res in
                    res.hidX = Int(targetPoint.hidX)
                    res.hidY = Int(targetPoint.hidY)
                }, reply: reply)
            }

        case "type-text", "type-secret", "type-pinyin":
            if let lockErr = checkLockScreenGuard(for: request) {
                reply(buildStatusResponse(ok: false, error: lockErr))
                return
            }
            guard let rawText = request.text, !rawText.isEmpty else {
                reply(AutomationResponse(ok: false, error: "文本不能为空。"))
                return
            }
            guard typing == nil else {
                reply(buildStatusResponse(ok: false, error: "已有文本正在键入，请先等待完成或调用 cancel-typing。"))
                return
            }
            refresh()
            guard let canvas, canvas.routesInput else {
                reply(buildStatusResponse(ok: false, error: "当前不允许键鼠转发（\(buildStatusResponse().routingState ?? "未就绪")）。"))
                return
            }
            let isSecret = request.command == "type-secret" || request.isSecret == true
            let isPinyin = request.command == "type-pinyin"
            var allowMultiline = isSecret ? false : (request.allowMultiline == true)
            let typingMode: TextTypingMode
            let text: String
            var generatedPinyin: String?
            if isPinyin {
                let commitMode: PinyinCommitMode
                if let rawCommit = request.pinyinCommit {
                    guard let parsed = PinyinCommitMode.parse(rawCommit) else {
                        reply(AutomationResponse(ok: false, error: "--commit 仅支持 space、enter 或 none。"))
                        return
                    }
                    commitMode = parsed
                } else {
                    commitMode = .space
                }
                if commitMode == .enter { allowMultiline = true }
                switch TextTyper.pinyinSequence(for: rawText, commit: commitMode, allowMultiline: allowMultiline) {
                case .success(let converted):
                    guard !converted.isEmpty else {
                        reply(AutomationResponse(ok: false, error: "转换后的拼音序列为空。"))
                        return
                    }
                    text = converted
                    generatedPinyin = converted
                    typingMode = .ascii
                case .failure(let issue):
                    reply(buildStatusResponse(ok: false, error: issue.localizedDescription))
                    return
                }
            } else if isSecret {
                text = rawText
                typingMode = .ascii
            } else if let rawMode = request.typingMode {
                guard let parsed = TextTypingMode.parse(rawMode) else {
                    reply(AutomationResponse(ok: false, error: "不支持的输入模式：\(rawMode)（仅支持 ascii 或 alt-gbk）。"))
                    return
                }
                text = rawText
                typingMode = parsed
            } else {
                text = rawText
                typingMode = .ascii
            }
            if let issue = TextTyper.validate(text, leds: keyboard.leds, allowMultiline: allowMultiline, mode: typingMode) {
                reply(buildStatusResponse(ok: false, error: issue.localizedDescription))
                return
            }
            let wait = request.wait == true || observation.hasAny
            var didReply = false
            var timeoutWork: DispatchWorkItem?
            let finishWait: @MainActor (TextTypingResult?) -> Void = { [weak self] result in
                guard !didReply else { return }
                didReply = true
                timeoutWork?.cancel()
                timeoutWork = nil
                guard let self else {
                    reply(AutomationResponse(ok: false, error: "应用已退出。"))
                    return
                }
                let doneNs = DispatchTime.now().uptimeNanoseconds
                let elapsed = Int((doneNs - startTime) / 1_000_000)
                if let result {
                    switch result {
                    case .completed:
                        if observation.hasAny {
                            self.finishWithPostObservation(
                                observation, frontBefore: frontBefore, startTime: startTime,
                                actionCompletedNs: doneNs, allowWhenLocked: request.allowWhenLocked == true,
                                configure: { res in res.pinyinText = generatedPinyin },
                                reply: reply
                            )
                        } else {
                            var res = self.buildStatusResponse(ok: true)
                            res.pinyinText = generatedPinyin
                            res.elapsedMs = elapsed
                            res.frontmostAppBefore = frontBefore
                            res.frontmostAppAfter = self.currentFrontmostApp()
                            reply(res)
                        }
                    case .cancelled:
                        var res = self.buildStatusResponse(ok: false, error: "逐字键入已取消。")
                        res.pinyinText = generatedPinyin
                        res.elapsedMs = elapsed
                        res.frontmostAppBefore = frontBefore
                        res.frontmostAppAfter = self.currentFrontmostApp()
                        reply(res)
                    case .failed(_, let reason):
                        var res = self.buildStatusResponse(ok: false, error: reason)
                        res.pinyinText = generatedPinyin
                        res.elapsedMs = elapsed
                        res.frontmostAppBefore = frontBefore
                        res.frontmostAppAfter = self.currentFrontmostApp()
                        reply(res)
                    }
                } else {
                    var res = self.buildStatusResponse(ok: false, error: "等待键入超时，任务仍在后台运行（可查 status 或 cancel-typing）。")
                    res.pinyinText = generatedPinyin
                    res.elapsedMs = elapsed
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                }
            }
            // Fast batched LED checks + consecutive Shift coalescing for CLI text typing.
            let ledInterval = isSecret ? 4 : 16
            guard startTyping(text, allowMultiline: allowMultiline, isSecret: isSecret, silentCompletion: true,
                              ledCheckInterval: ledInterval, coalesceShift: true, mode: typingMode,
                              onResult: wait ? { result in finishWait(result) } : nil) != nil else {
                reply(buildStatusResponse(ok: false, error: "无法启动逐字键入。"))
                return
            }
            if wait {
                let sec = max(1.0, min(600.0, request.timeoutSeconds ?? 120.0))
                let work = DispatchWorkItem { finishWait(nil) }
                timeoutWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + sec, execute: work)
            } else {
                var res = buildStatusResponse(ok: true)
                res.pinyinText = generatedPinyin
                res.frontmostAppBefore = frontBefore
                res.frontmostAppAfter = currentFrontmostApp()
                reply(res)
            }

        case "send-combo":
            if let lockErr = checkLockScreenGuard(for: request) {
                reply(buildStatusResponse(ok: false, error: lockErr))
                return
            }
            guard let name = request.combo, let reports = AutomationProtocol.comboReports(named: name) else {
                reply(AutomationResponse(ok: false, error: "不支持的组合键：\(request.combo ?? "")"))
                return
            }
            refresh()
            guard let canvas, canvas.routesInput else {
                reply(buildStatusResponse(ok: false, error: "当前不允许键鼠转发（\(buildStatusResponse().routingState ?? "未就绪")）。"))
                return
            }
            serial.sendKeyReports(reports)
            let doneNs = DispatchTime.now().uptimeNanoseconds
            finishWithPostObservation(observation, frontBefore: frontBefore, startTime: startTime,
                                      actionCompletedNs: doneNs, allowWhenLocked: request.allowWhenLocked == true,
                                      reply: reply)

        case "press-key":
            if let lockErr = checkLockScreenGuard(for: request) {
                reply(buildStatusResponse(ok: false, error: lockErr))
                return
            }
            guard let key = request.key else {
                reply(AutomationResponse(ok: false, error: "press-key 缺少键名。"))
                return
            }
            let reports: [KeyboardReport]
            switch AutomationProtocol.validateKeyChord(key: key, modifiers: request.modifiers ?? []) {
            case .success(let built): reports = built
            case .failure(let err):
                reply(AutomationResponse(ok: false, error: err.message))
                return
            }
            refresh()
            guard let canvas, canvas.routesInput else {
                reply(buildStatusResponse(ok: false, error: "当前不允许键鼠转发（\(buildStatusResponse().routingState ?? "未就绪")）。"))
                return
            }
            serial.sendKeyReports(reports)
            let doneNs = DispatchTime.now().uptimeNanoseconds
            finishWithPostObservation(observation, frontBefore: frontBefore, startTime: startTime,
                                      actionCompletedNs: doneNs, allowWhenLocked: request.allowWhenLocked == true,
                                      reply: reply)

        case "ocr":
            let ocrLevel: OCRRecognitionLevel
            switch AutomationProtocol.resolveOCRLevel(request.ocrLevel) {
            case .success(let l): ocrLevel = l
            case .failure(let err):
                reply(AutomationResponse(ok: false, error: err.message))
                return
            }
            let includeBoxes = request.includeBoxes == true
            let allowLocked = request.allowWhenLocked == true
            captureFrameForAutomation(minTimestampNs: 0, maxCacheAgeMs: 120, timeoutSeconds: 1.8) { [weak self] frameResult in
                guard let self else { reply(AutomationResponse(ok: false, error: "应用已退出。")); return }
                let image: CGImage
                switch frameResult {
                case .success(let img): image = img
                case .failure(let err):
                    var res = self.buildStatusResponse(ok: false, error: err.message)
                    res.elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                    return
                }
                let isBlack = ScreenTools.isBlackFrame(image)
                if isBlack && self.isMacScreenLocked() && !allowLocked {
                    var res = self.buildStatusResponse(ok: false, error: "本机 Mac 处于锁屏状态，采集画面为纯黑帧（解锁后重试，或显式传 --allow-locked）。")
                    res.videoWidth = image.width
                    res.videoHeight = image.height
                    res.frameBlack = true
                    res.elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                    return
                }
                let cropRect: CGRect?
                if let region = request.region {
                    switch region.resolveNormalizedRect(videoWidth: image.width, videoHeight: image.height) {
                    case .success(let rect): cropRect = rect
                    case .failure(let err):
                        reply(AutomationResponse(ok: false, error: err.message))
                        return
                    }
                } else {
                    cropRect = nil
                }
                ScreenTools.recognizeTextDetailed(in: image, normalizedCrop: cropRect, level: ocrLevel) { [weak self] result in
                    guard let self else { reply(AutomationResponse(ok: false, error: "应用已退出。")); return }
                    let elapsed = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                    switch result {
                    case .success(let detailed):
                        var res = self.buildStatusResponse(ok: true)
                        res.text = detailed.text
                        res.lines = detailed.lines
                        res.empty = false
                        if includeBoxes { res.items = detailed.items }
                        res.videoWidth = image.width
                        res.videoHeight = image.height
                        res.frameBlack = isBlack
                        res.elapsedMs = elapsed
                        res.frontmostAppBefore = frontBefore
                        res.frontmostAppAfter = self.currentFrontmostApp()
                        reply(res)
                    case .failure(let error):
                        if let toolErr = error as? ScreenToolsError, toolErr == .noTextFound {
                            var res = self.buildStatusResponse(ok: true)
                            res.text = ""
                            res.lines = []
                            res.empty = true
                            if includeBoxes { res.items = [] }
                            res.videoWidth = image.width
                            res.videoHeight = image.height
                            res.frameBlack = isBlack
                            res.elapsedMs = elapsed
                            res.frontmostAppBefore = frontBefore
                            res.frontmostAppAfter = self.currentFrontmostApp()
                            reply(res)
                        } else {
                            var res = self.buildStatusResponse(ok: false, error: error.localizedDescription)
                            res.videoWidth = image.width
                            res.videoHeight = image.height
                            res.frameBlack = isBlack
                            res.elapsedMs = elapsed
                            res.frontmostAppBefore = frontBefore
                            res.frontmostAppAfter = self.currentFrontmostApp()
                            reply(res)
                        }
                    }
                }
            }

        case "screenshot":
            guard let outPath = request.outputPath, !outPath.isEmpty else {
                reply(AutomationResponse(ok: false, error: "缺少输出路径 --out。"))
                return
            }
            let imgOpts: (maxDim: Int?, format: ScreenshotFormat, quality: Double)
            switch AutomationProtocol.resolveImageOptions(
                maxDim: request.maxDim, formatRaw: request.imageFormat, quality: request.imageQuality
            ) {
            case .success(let v): imgOpts = v
            case .failure(let err):
                reply(AutomationResponse(ok: false, error: err.message))
                return
            }
            let allowLocked = request.allowWhenLocked == true
            let outURL = URL(fileURLWithPath: outPath)
            captureFrameForAutomation(minTimestampNs: 0, maxCacheAgeMs: 120, timeoutSeconds: 1.8) { [weak self] frameResult in
                guard let self else { reply(AutomationResponse(ok: false, error: "应用已退出。")); return }
                let image: CGImage
                switch frameResult {
                case .success(let img): image = img
                case .failure(let err):
                    var res = self.buildStatusResponse(ok: false, error: err.message)
                    res.elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                    return
                }
                let isBlack = ScreenTools.isBlackFrame(image)
                if isBlack && self.isMacScreenLocked() && !allowLocked {
                    var res = self.buildStatusResponse(ok: false, error: "本机 Mac 处于锁屏状态，采集画面为纯黑帧（解锁后重试，或显式传 --allow-locked）。")
                    res.videoWidth = image.width
                    res.videoHeight = image.height
                    res.frameBlack = true
                    res.elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                    return
                }
                let targetImage: CGImage
                if let region = request.region {
                    let cropRect: CGRect
                    switch region.resolveNormalizedRect(videoWidth: image.width, videoHeight: image.height) {
                    case .success(let rect): cropRect = rect
                    case .failure(let err):
                        reply(AutomationResponse(ok: false, error: err.message))
                        return
                    }
                    guard let cropped = ScreenTools.crop(image, normalizedRect: cropRect) else {
                        var res = self.buildStatusResponse(ok: false, error: ScreenToolsError.emptySelection.localizedDescription)
                        res.frontmostAppBefore = frontBefore
                        res.frontmostAppAfter = self.currentFrontmostApp()
                        reply(res)
                        return
                    }
                    targetImage = cropped
                } else {
                    targetImage = image
                }
                ScreenTools.saveImageAsync(
                    targetImage, toExactURL: outURL,
                    format: imgOpts.format, quality: imgOpts.quality, maxDimension: imgOpts.maxDim
                ) { [weak self] result in
                    guard let self else { reply(AutomationResponse(ok: false, error: "应用已退出。")); return }
                    let elapsed = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                    switch result {
                    case .success(let info):
                        var res = self.buildStatusResponse(ok: true)
                        res.outputPath = info.url.path
                        res.videoWidth = image.width
                        res.videoHeight = image.height
                        res.outputWidth = info.width
                        res.outputHeight = info.height
                        res.outputFormat = info.format.rawValue
                        res.frameBlack = isBlack
                        res.elapsedMs = elapsed
                        res.frontmostAppBefore = frontBefore
                        res.frontmostAppAfter = self.currentFrontmostApp()
                        reply(res)
                    case .failure(let error):
                        var res = self.buildStatusResponse(ok: false, error: error.localizedDescription)
                        res.frameBlack = isBlack
                        res.elapsedMs = elapsed
                        res.frontmostAppBefore = frontBefore
                        res.frontmostAppAfter = self.currentFrontmostApp()
                        reply(res)
                    }
                }
            }

        case "usb-status":
            guard let transfer else {
                reply(buildStatusResponse(ok: false, error: "中转 U 盘模块尚未初始化。"))
                return
            }
            transfer.automationStatus { [weak self] status in
                guard let self else { reply(AutomationResponse(ok: false, error: "应用已退出。")); return }
                var res = self.buildStatusResponse(ok: true)
                res.usb = status
                res.elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                res.frontmostAppBefore = frontBefore
                res.frontmostAppAfter = self.currentFrontmostApp()
                reply(res)
            }

        case "usb-send-text":
            guard let transfer else {
                reply(buildStatusResponse(ok: false, error: "中转 U 盘模块尚未初始化。"))
                return
            }
            guard let text = request.text, !text.isEmpty else {
                reply(AutomationResponse(ok: false, error: "usb-send-text 文本不能为空。"))
                return
            }
            let filename = request.usbFilename ?? "剪贴板.txt"
            let legacyCRLF = request.usbLegacyCRLF == true
            let eject = request.usbEject ?? true
            transfer.automationSendText(text, filename: filename, legacyCRLF: legacyCRLF, eject: eject, volumeFilter: request.usbVolume) { [weak self] result in
                guard let self else { reply(AutomationResponse(ok: false, error: "应用已退出。")); return }
                let elapsed = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                switch result {
                case .success(let info):
                    var res = self.buildStatusResponse(ok: true)
                    res.usbBatch = info.batchName
                    res.usbVolume = info.volumeName
                    res.usbEjected = info.ejected
                    res.elapsedMs = elapsed
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                case .failure(let error):
                    var res = self.buildStatusResponse(ok: false, error: error.localizedDescription)
                    res.elapsedMs = elapsed
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                }
            }

        case "usb-send-files":
            guard let transfer else {
                reply(buildStatusResponse(ok: false, error: "中转 U 盘模块尚未初始化。"))
                return
            }
            guard let files = request.usbFiles, !files.isEmpty else {
                reply(AutomationResponse(ok: false, error: "usb-send-files 缺少文件或文件夹路径。"))
                return
            }
            let eject = request.usbEject ?? true
            transfer.automationSendFiles(files, eject: eject, volumeFilter: request.usbVolume) { [weak self] result in
                guard let self else { reply(AutomationResponse(ok: false, error: "应用已退出。")); return }
                let elapsed = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                switch result {
                case .success(let info):
                    var res = self.buildStatusResponse(ok: true)
                    res.usbBatch = info.batchName
                    res.usbVolume = info.volumeName
                    res.usbEjected = info.ejected
                    res.elapsedMs = elapsed
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                case .failure(let error):
                    var res = self.buildStatusResponse(ok: false, error: error.localizedDescription)
                    res.elapsedMs = elapsed
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                }
            }

        case "usb-eject":
            guard let transfer else {
                reply(buildStatusResponse(ok: false, error: "中转 U 盘模块尚未初始化。"))
                return
            }
            transfer.automationEject(volumeFilter: request.usbVolume) { [weak self] result in
                guard let self else { reply(AutomationResponse(ok: false, error: "应用已退出。")); return }
                let elapsed = Int((DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000)
                switch result {
                case .success(let volName):
                    var res = self.buildStatusResponse(ok: true)
                    res.usbVolume = volName
                    res.usbEjected = true
                    res.elapsedMs = elapsed
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                case .failure(let error):
                    var res = self.buildStatusResponse(ok: false, error: error.localizedDescription)
                    res.elapsedMs = elapsed
                    res.frontmostAppBefore = frontBefore
                    res.frontmostAppAfter = self.currentFrontmostApp()
                    reply(res)
                }
            }

        case "set":
            if let v = request.viewOnly, v != viewOnlyMode {
                viewOnlyMode = v
                if v {
                    activeMouseCancel?()
                    canvas?.releaseInput()
                }
            }
            if let bg = request.backgroundControl {
                defaults.set(bg, forKey: "backgroundControl")
            }
            if let modeRaw = request.mappingMode {
                guard let mode = KeyboardMappingMode(rawValue: modeRaw) else {
                    reply(AutomationResponse(ok: false, error: "不支持的键盘映射模式：\(modeRaw)"))
                    return
                }
                defaults.set(mode.rawValue, forKey: "keyboardMappingMode")
                updateCloseMenuShortcut()
            }
            if let z = request.zoom {
                if z <= 1.01 { canvas?.resetMagnification() }
                else { canvas?.setMagnificationScale(CGFloat(min(4.0, max(1.0, z)))) }
            }
            if let f = request.frozen, f != frozen {
                if !f {
                    screenSession.resume()
                    canvas?.setFrozenImage(nil)
                } else if let source = currentSource, let req = screenSession.beginFreeze(source) {
                    activeMouseCancel?()
                    refresh()
                    capture.captureCurrentFrame { [weak self] image in
                        guard let self else { reply(AutomationResponse(ok: false, error: "应用已退出。")); return }
                        if self.currentSource == req.source && self.screenSession.receive(image, for: req), let image {
                            self.canvas?.setFrozenImage(image)
                            self.refresh()
                            var res = self.buildStatusResponse(ok: true)
                            res.frontmostAppBefore = frontBefore
                            res.frontmostAppAfter = self.currentFrontmostApp()
                            reply(res)
                        } else {
                            self.refresh()
                            var res = self.buildStatusResponse(ok: false, error: "冻结当前画面失败，请确认视频流在线。")
                            res.frontmostAppBefore = frontBefore
                            res.frontmostAppAfter = self.currentFrontmostApp()
                            reply(res)
                        }
                    }
                    return
                } else {
                    reply(buildStatusResponse(ok: false, error: "视频流离线，无法冻结画面。"))
                    return
                }
            }
            refresh()
            var res = buildStatusResponse(ok: true)
            res.frontmostAppBefore = frontBefore
            res.frontmostAppAfter = currentFrontmostApp()
            reply(res)

        case "reconnect-video":
            activeMouseCancel?()
            switchingVideo = true
            invalidateScreen()
            refresh()
            capture.reconnect()
            var res = buildStatusResponse(ok: true)
            res.frontmostAppBefore = frontBefore
            res.frontmostAppAfter = currentFrontmostApp()
            reply(res)

        case "reconnect-input":
            guard !switchingVideo, let path = pairing.path(for: video) else {
                reply(buildStatusResponse(ok: false, error: "尚未确认视频与串口配对，无法重连键鼠。"))
                return
            }
            activeMouseCancel?()
            manuallyDisconnected = false
            serial.setAutoConnectEnabled(true)
            serial.select(path)
            refresh()
            var res = buildStatusResponse(ok: true)
            res.frontmostAppBefore = frontBefore
            res.frontmostAppAfter = currentFrontmostApp()
            reply(res)

        default:
            reply(AutomationResponse(ok: false, error: "未知命令：\(request.command)"))
        }
    }

    // MARK: - Termination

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
        if selectingForOCR { cancelOCRSelection() }
        if frozen && screenSession.image == nil { screenSession.resume() }
        (window?.attachedSheet as? QuickSendTextPanel)?.cancelOperation(nil)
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
        if let activity = appNapActivity {
            ProcessInfo.processInfo.endActivity(activity)
            appNapActivity = nil
        }
        activeMouseCancel?()
        automationServer?.stop()
        automationServer = nil
        invalidateScreen()
        syncPresentationOptions()
        saveFrame()
        audio.stop()
        capture.stop()
        serial.stopHotplugMonitor()
        serial.releaseAndClose(timeout: 0.35) { confirmed in
            if !confirmed { NSLog("NanoKVM quit: input release was not confirmed before closing serial") }
            attempt.serialClosed()
        }
    }
}
