import AppKit
import AVFoundation

struct WindowMoveState {
    private(set) var moving = false

    mutating func begin() { moving = true }
    mutating func cancel() { moving = false }

    mutating func checkRelease(pressedButtons: Int) -> Bool {
        guard moving, pressedButtons & 1 == 0 else { return false }
        moving = false
        return true
    }
}

final class PixelWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        // NSWindow can change both key status and first responder before dispatching the down.
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if let canvas = contentView as? PixelView, !isKeyWindow || firstResponder !== canvas || !NSApp.isActive {
                canvas.markActivation(event)
            }
        default: break
        }
        super.sendEvent(event)
    }
}

/// Interactive drag-selection overlay for native-resolution OCR and region capture.
private final class RegionSelectionOverlay: NSView {
    private let maskLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private let hintLabel = NSTextField(labelWithString: "拖拽框选要识别的文字区域 · 双击识别整屏 · Esc 取消")
    private var dragStart: NSPoint?
    private var selectionRect: NSRect = .zero

    var onComplete: ((NSRect?) -> Void)?
    var onCancel: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        autoresizingMask = [.width, .height]

        maskLayer.fillRule = .evenOdd
        maskLayer.fillColor = NSColor.black.withAlphaComponent(0.38).cgColor
        layer?.addSublayer(maskLayer)

        borderLayer.fillColor = NSColor.clear.cgColor
        borderLayer.strokeColor = NSColor.systemBlue.withAlphaComponent(0.95).cgColor
        borderLayer.lineWidth = 2
        borderLayer.lineDashPattern = [5, 3]
        layer?.addSublayer(borderLayer)

        hintLabel.font = .systemFont(ofSize: 12, weight: .medium)
        hintLabel.textColor = .white
        hintLabel.backgroundColor = NSColor.black.withAlphaComponent(0.72)
        hintLabel.isBezeled = false
        hintLabel.drawsBackground = true
        hintLabel.alignment = .center
        hintLabel.wantsLayer = true
        hintLabel.layer?.cornerRadius = 6
        hintLabel.layer?.masksToBounds = true
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hintLabel)
        NSLayoutConstraint.activate([
            hintLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            hintLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -24),
            hintLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -12),
            hintLabel.heightAnchor.constraint(equalToConstant: 26)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        updatePaths()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onComplete?(nil) // Double-click runs full-frame OCR.
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        dragStart = point
        selectionRect = NSRect(origin: point, size: .zero)
        updatePaths()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return }
        let current = convert(event.locationInWindow, from: nil)
        let clampedX = max(bounds.minX, min(bounds.maxX, current.x))
        let clampedY = max(bounds.minY, min(bounds.maxY, current.y))
        selectionRect = NSRect(x: min(start.x, clampedX), y: min(start.y, clampedY),
                               width: abs(clampedX - start.x), height: abs(clampedY - start.y))
        updatePaths()
    }

    override func mouseUp(with event: NSEvent) {
        guard dragStart != nil else { return }
        dragStart = nil
        let rect = selectionRect.standardized
        selectionRect = .zero
        updatePaths()
        if rect.width >= 6 && rect.height >= 6 {
            onComplete?(rect)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    private func updatePaths() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskLayer.frame = bounds
        borderLayer.frame = bounds
        let outer = CGMutablePath()
        outer.addRect(bounds)
        let rect = selectionRect.standardized
        if rect.width >= 2 && rect.height >= 2 {
            outer.addRect(rect)
            borderLayer.path = CGPath(rect: rect, transform: nil)
        } else {
            borderLayer.path = nil
        }
        maskLayer.path = outer
        CATransaction.commit()
    }
}

enum RegionSelectionResult: Equatable {
    case fullFrame
    case region(CGRect)
    case invalid
}

final class PixelView: NSView {
    private let serial: KVMSerial
    private let preview: AVCaptureVideoPreviewLayer
    private let frozenLayer = CALayer()
    private let focusBorderLayer = CALayer()
    private var selectionOverlay: RegionSelectionOverlay?
    private(set) var input = InputState()
    private var tracking: NSTrackingArea?
    private var keyUpMonitor: Any?
    private var backgroundKeyMonitor: Any?
    private var optionPeekMonitor: Any?
    private var activation: (number: Int, timestamp: TimeInterval)?
    private var hover = CGPoint(x: 0.5, y: 0.5)
    private var magnification = MagnificationState()
    private var magnifyScrollAccumulator: Double = 0
    private var magnifyScrollReleased = false
    private(set) var suppressedBackgroundWinClickCount = 0
    var suppressedSoloCommandTapCount: Int { input.suppressedSoloCommandTapCount }
    private var panningMagnification: (button: UInt8, start: NSPoint, last: NSPoint, moved: Bool)?
    private var frozenAspect: CGFloat?
    private var resize: (handle: ResizeHandle, frame: NSRect, start: NSPoint, area: NSRect)?
    private var move = WindowMoveState()
    private var moveCheck: DispatchWorkItem?
    private var canvasValue = ""
    private var optionPeekActive = false
    private let invisibleCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    var onPasteText: ((String?) -> Void)?
    var canDropFiles: (() -> Bool)?
    var onDropFiles: (([URL]) -> Bool)?
    var onRestore: (() -> Void)?
    var onResize: ((CGFloat, Bool) -> Void)?
    var onAdjustmentChanged: (() -> Void)?
    var onCancelTyping: (() -> Void)?
    var onActivate: (() -> Void)?
    var onMagnificationChanged: ((CGFloat) -> Void)?
    var onOptionPeekChanged: ((Bool) -> Void)?
    var onRequestContextMenu: ((NSEvent) -> Void)?
    var onRegionSelected: ((RegionSelectionResult) -> Void)?
    var onRegionCancelled: (() -> Void)?
    var onOverlayLayout: (() -> Void)?
    var onManualInput: (() -> Void)?

    var aspect: CGFloat = 16.0 / 9.0
    var sourcePixels: CGSize = CGSize(width: 1920, height: 1080)
    var magnified: Bool { magnification.isActive }
    var magnificationScale: CGFloat { magnification.scale }
    var isAdjustingWindow: Bool { move.moving || resize != nil || panningMagnification != nil }
    var isFrozen: Bool { !frozenLayer.isHidden }
    var isSelectingRegion: Bool { selectionOverlay != nil }

    var isFullScreen = false {
        didSet {
            guard oldValue != isFullScreen else { return }
            if isFullScreen { cancelAdjustment() }
            window?.invalidateCursorRects(for: self)
        }
    }
    var resizeLocked = false {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    var showLocalCursor = false {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    var showsFocusBorder = true {
        didSet { updateFocusBorder() }
    }
    var allowsBackgroundInput = false
    var mappingMode: KeyboardMappingMode {
        get { input.mappingMode }
        set {
            guard input.mappingMode != newValue else { return }
            if routesInput { releaseInput() }
            input.mappingMode = newValue
        }
    }
    var cmdVPastesRemote: Bool {
        get { input.cmdVPastesRemote }
        set {
            guard input.cmdVPastesRemote != newValue else { return }
            if routesInput { releaseInput() }
            input.cmdVPastesRemote = newValue
        }
    }
    var routingState: InputRoutingState = .waitingForVideo {
        didSet {
            guard oldValue != routingState else { return }
            if oldValue.allowsForwarding {
                // Entering text typing must preserve already-queued key chords in
                // SerialMachine; SerialDriver.startTyping drains them before its release barrier.
                if routingState == .typingText { resetLocalInput() }
                else { releaseInput() }
            } else if routesInput {
                resetLocalInput()
            }
            updateFocusBorder()
            window?.invalidateCursorRects(for: self)
        }
    }
    var routesInput: Bool { routingState.allowsForwarding }
    private var edgesEnabled: Bool { !(resizeLocked && routesInput) && !isSelectingRegion && !isFullScreen }

    init(session: AVCaptureSession, serial: KVMSerial) {
        self.serial = serial
        preview = AVCaptureVideoPreviewLayer(session: session)
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.cgColor
        preview.videoGravity = .resizeAspect
        layer?.addSublayer(preview)

        frozenLayer.contentsGravity = .resizeAspect
        frozenLayer.isHidden = true
        layer?.addSublayer(frozenLayer)

        focusBorderLayer.borderWidth = 1.5
        focusBorderLayer.backgroundColor = NSColor.clear.cgColor
        focusBorderLayer.zPosition = 500
        layer?.addSublayer(focusBorderLayer)
        updateFocusBorder()

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("kvm.canvas")
        setAccessibilityLabel("NanoKVM 被控画面")
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let keyUpMonitor { NSEvent.removeMonitor(keyUpMonitor) }
        if let backgroundKeyMonitor { NSEvent.removeMonitor(backgroundKeyMonitor) }
        if let optionPeekMonitor { NSEvent.removeMonitor(optionPeekMonitor) }
    }

    func updateAccessibilityValue(_ value: String) {
        guard value != canvasValue else { return }
        canvasValue = value
        setAccessibilityValue(value)
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    func setFrozenImage(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frozenLayer.contents = image
        frozenLayer.isHidden = (image == nil)
        CATransaction.commit()
        if let image, image.height > 0 {
            frozenAspect = CGFloat(image.width) / CGFloat(image.height)
        } else {
            frozenAspect = nil
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    func beginRegionSelection(frozenImage: CGImage) {
        if routesInput { releaseInput() }
        setFrozenImage(frozenImage)
        let imageAspect = frozenImage.height > 0 ? CGFloat(frozenImage.width) / CGFloat(frozenImage.height) : aspect
        selectionOverlay?.removeFromSuperview()
        let overlay = RegionSelectionOverlay(frame: bounds)
        overlay.onComplete = { [weak self] viewRect in
            guard let self else { return }
            let result: RegionSelectionResult
            if let viewRect {
                if let normalized = normalizedVideoRect(viewRect, in: self.preview.frame, aspect: imageAspect) {
                    result = .region(normalized)
                } else {
                    result = .invalid
                }
            } else {
                result = .fullFrame
            }
            self.endRegionSelection()
            self.onRegionSelected?(result)
        }
        overlay.onCancel = { [weak self] in
            guard let self else { return }
            self.endRegionSelection()
            self.onRegionCancelled?()
        }
        addSubview(overlay)
        selectionOverlay = overlay
        window?.invalidateCursorRects(for: self)
    }

    func endRegionSelection() {
        selectionOverlay?.onComplete = nil
        selectionOverlay?.onCancel = nil
        selectionOverlay?.removeFromSuperview()
        selectionOverlay = nil
        window?.invalidateCursorRects(for: self)
    }

    private func updateFocusBorder() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        focusBorderLayer.frame = bounds
        guard showsFocusBorder else {
            focusBorderLayer.isHidden = true
            CATransaction.commit()
            return
        }
        focusBorderLayer.isHidden = false
        switch routingState {
        case .forwarding:
            let color: NSColor = (allowsBackgroundInput && !(window?.isKeyWindow == true && NSApp.isActive))
                ? .systemPurple.withAlphaComponent(0.7)
                : .systemGreen.withAlphaComponent(0.65)
            focusBorderLayer.borderColor = color.cgColor
            focusBorderLayer.borderWidth = 1.5
        case .viewOnly:
            focusBorderLayer.borderColor = NSColor.systemBlue.withAlphaComponent(0.65).cgColor
            focusBorderLayer.borderWidth = 1.5
        case .frozen, .selectingRegion:
            focusBorderLayer.borderColor = NSColor.systemOrange.withAlphaComponent(0.8).cgColor
            focusBorderLayer.borderWidth = 2.0
        case .videoOffline, .keyboardOffline, .waitingForTarget, .pairingUnconfirmed:
            focusBorderLayer.borderColor = NSColor.systemRed.withAlphaComponent(0.5).cgColor
            focusBorderLayer.borderWidth = 1.5
        default:
            focusBorderLayer.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
            focusBorderLayer.borderWidth = 1.0
        }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyUpMonitor { NSEvent.removeMonitor(keyUpMonitor) }
        if let backgroundKeyMonitor { NSEvent.removeMonitor(backgroundKeyMonitor) }
        if let optionPeekMonitor { NSEvent.removeMonitor(optionPeekMonitor) }
        keyUpMonitor = nil
        backgroundKeyMonitor = nil
        optionPeekMonitor = nil
        guard window != nil else { return }
        // AppKit may consume keyUp for a key equivalent while Command remains held.
        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            guard let self, event.modifierFlags.contains(.command),
                  event.window == nil || event.window === self.window, self.releaseKey(event) else { return event }
            return nil
        }
        // Track lone Option hold so the floating quick bar can peek on demand.
        optionPeekMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self, event.window == nil || event.window === self.window else { return event }
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let peek = flags == .option
            if peek != self.optionPeekActive {
                self.optionPeekActive = peek
                self.onOptionPeekChanged?(peek)
            }
            return event
        }
        // When opt-in background forwarding is enabled, AppKit drops key events
        // posted to this inactive process because NSApp.keyWindow is nil.
        backgroundKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self, self.isBackgroundForwardingReady,
                  event.window == nil || event.window === self.window else { return event }
            switch event.type {
            case .flagsChanged:
                self.flagsChanged(with: event)
                return nil
            case .keyDown:
                if !self.performKeyEquivalent(with: event) { self.keyDown(with: event) }
                return nil
            case .keyUp:
                self.keyUp(with: event)
                return nil
            default:
                return event
            }
        }
    }

    private var isBackgroundForwardingReady: Bool {
        guard allowsBackgroundInput, routesInput, !NSApp.isHidden, let window,
              window.attachedSheet == nil, window.isVisible, !window.isMiniaturized else { return false }
        return !NSApp.isActive || !window.isKeyWindow
    }

    override func accessibilityPerformPress() -> Bool {
        onActivate?()
        return true
    }

    override var acceptsFirstResponder: Bool { true }

    fileprivate func markActivation(_ event: NSEvent) {
        activation = (event.eventNumber, event.timestamp)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        if let event { markActivation(event) }
        return true
    }

    private func resetLocalInput() {
        input.reset(heldModifiers: HIDModifiers(macFlags: NSEvent.modifierFlags.rawValue))
        if optionPeekActive {
            optionPeekActive = false
            onOptionPeekChanged?(false)
        }
    }

    func resetLocalModifiersOnly() {
        resetLocalInput()
    }

    func releaseInput() {
        resetLocalInput()
        serial.resetInput()
    }

    // A sheet or deactivation may take the mouse-up away from the canvas.
    func cancelAdjustment() {
        resize = nil
        panningMagnification = nil
        move.cancel()
        moveCheck?.cancel()
        moveCheck = nil
    }

    // AppKit may return from performDrag early and consume the eventual mouseUp.
    private func checkMoveEnd() {
        guard move.moving else { return }
        moveCheck?.cancel()
        moveCheck = nil
        if move.checkRelease(pressedButtons: NSEvent.pressedMouseButtons) {
            onAdjustmentChanged?()
        } else {
            let check = DispatchWorkItem { [weak self] in self?.checkMoveEnd() }
            moveCheck = check
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(30), execute: check)
        }
    }

    private func files(from board: NSPasteboard) -> [URL] {
        board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard canDropFiles?() == true, sender.draggingSourceOperationMask.contains(.copy),
              !files(from: sender.draggingPasteboard).isEmpty else { return [] }
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = files(from: sender.draggingPasteboard)
        guard canDropFiles?() == true, !urls.isEmpty else { return false }
        releaseInput()
        return onDropFiles?(urls) == true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let viewport = magnification.viewport(in: bounds)
        let scale = window?.backingScaleFactor ?? 1
        preview.frame = viewport
        preview.magnificationFilter = magnified ? .nearest : .linear
        preview.contentsScale = scale
        frozenLayer.frame = viewport
        frozenLayer.magnificationFilter = magnified ? .nearest : .linear
        frozenLayer.contentsScale = scale
        focusBorderLayer.frame = bounds
        CATransaction.commit()
        selectionOverlay?.frame = bounds
        onOverlayLayout?()
        window?.invalidateCursorRects(for: self)
    }

    func toggleMagnification() {
        if routesInput { releaseInput() }
        magnification.toggle(at: hover, defaultScale: 2)
        applyMagnificationLayout()
    }

    func setMagnificationScale(_ scale: CGFloat) {
        if routesInput { releaseInput() }
        magnification.setScale(scale, at: hover)
        applyMagnificationLayout()
    }

    func resetMagnification() {
        guard magnification.isActive else { return }
        if routesInput { releaseInput() }
        magnification.reset()
        applyMagnificationLayout()
    }

    private func applyMagnificationLayout() {
        needsLayout = true
        layoutSubtreeIfNeeded()
        onMagnificationChanged?(magnification.scale)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect],
                                  owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isSelectingRegion {
            addCursorRect(bounds, cursor: .crosshair)
            return
        }
        if routesInput && !showLocalCursor {
            let inset = edgesEnabled ? ResizeHandle.inset : 0
            addCursorRect(bounds.insetBy(dx: inset, dy: inset), cursor: invisibleCursor)
        }
        if edgesEnabled {
            for (handle, rect) in ResizeHandle.zones(in: bounds) { addCursorRect(rect, cursor: handle.cursor) }
        }
    }

    private func handle(at point: NSPoint, activating: Bool = false) -> ResizeHandle? {
        guard edgesEnabled || (activating && !isSelectingRegion && !isFullScreen) else { return nil }
        return ResizeHandle.zones(in: bounds).first { $0.1.contains(point) }?.0
    }

    private func pointOverVisibleOverlay(_ point: NSPoint) -> Bool {
        subviews.contains { !$0.isHidden && $0.alphaValue > 0.05 && $0.frame.contains(point) }
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isSelectingRegion, window?.isKeyWindow == true, NSApp.isActive else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point), handle(at: point) == nil, !input.isActivationGesture,
              let position = videoPosition(point, in: preview.frame, aspect: aspect, clampToBounds: false) else { return }
        // Avoid overwriting the last meaningful hover target when passing through top overlays or the top exit edge.
        if (bounds.height <= 48 || point.y <= bounds.maxY - 14) && !pointOverVisibleOverlay(point) {
            hover = CGPoint(x: (point.x - bounds.minX) / bounds.width, y: (point.y - bounds.minY) / bounds.height)
        }
        if routesInput { serial.mouse(position, buttons: input.buttons, motion: true) }
    }

    private func beginPan(button: UInt8, at point: NSPoint) {
        // The routing transition queues both neutral reports before any local drag.
        if routesInput { routingState = .resizeMode }
        panningMagnification = (button, point, point, button == 1)
        onAdjustmentChanged?()
    }

    private func down(_ event: NSEvent, button: UInt8) {
        guard let window, window.attachedSheet == nil, !isSelectingRegion, !isAdjustingWindow else { return }
        let backgroundVisible = allowsBackgroundInput && window.isVisible && !window.isMiniaturized
        let backgroundReady = backgroundVisible && routesInput
        let point = convert(event.locationInWindow, from: nil)
        // When background control is enabled, clicks on a paused canvas (frozen / view-only / typing)
        // must silently be ignored without stealing foreground focus from the user.
        if backgroundVisible && !routesInput &&
            (routingState == .frozen || routingState == .viewOnly || routingState == .typingText) &&
            !event.modifierFlags.contains(.option) && handle(at: point, activating: false) == nil {
            return
        }
        let activating = !backgroundReady && (!window.isKeyWindow || window.firstResponder !== self || !NSApp.isActive ||
            (activation?.number == event.eventNumber && activation?.timestamp == event.timestamp))
        activation = nil
        let edge = handle(at: point, activating: activating)
        if activating {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(self)
        }
        // Option + Right click: pan magnified viewport on drag, or open local quick menu on click.
        if button == 2 && event.modifierFlags.contains(.option) {
            if magnified {
                beginPan(button: button, at: point)
            } else {
                onRequestContextMenu?(event)
            }
            return
        }
        // Local gestures remain available on the click that activates this window.
        if button == 1 && event.modifierFlags.contains(.option) {
            if magnified && event.modifierFlags.contains(.shift) {
                beginPan(button: button, at: point)
                return
            }
            if isFullScreen { return }
            move.begin()
            onAdjustmentChanged?()
            window.performDrag(with: event)
            checkMoveEnd()
            return
        }
        if button == 1, let edge, let screen = window.screen {
            if event.clickCount == 2 {
                if routesInput { releaseInput() }
                onRestore?()
                return
            }
            resize = (edge, window.frame, window.convertPoint(toScreen: event.locationInWindow), screen.visibleFrame)
            onAdjustmentChanged?()
            return
        }
        if activating {
            _ = input.beginMouseGesture(button: button, windowActive: false)
            return
        }
        guard routesInput, edge == nil, bounds.contains(point),
              let position = videoPosition(point, in: preview.frame, aspect: aspect, clampToBounds: false),
              input.beginMouseGesture(button: button, windowActive: true) else { return }
        send(input.synchronizeMouseModifiers(mouseModifiers(for: event)))
        onManualInput?()
        serial.mouse(position, buttons: input.buttons)
    }

    private func drag(_ event: NSEvent, button: UInt8) {
        if let panState = panningMagnification, panState.button == button {
            let point = convert(event.locationInWindow, from: nil)
            let dx = point.x - panState.last.x
            let dy = point.y - panState.last.y
            let moved = panState.moved || hypot(point.x - panState.start.x, point.y - panState.start.y) >= 4
            panningMagnification = (button, panState.start, point, moved)
            if moved {
                magnification.panBy(CGPoint(x: dx, y: dy), in: bounds)
                needsLayout = true
                layoutSubtreeIfNeeded()
            }
            return
        }
        if button == 1, let resize, let window {
            let point = window.convertPoint(toScreen: event.locationInWindow)
            let delta = NSPoint(x: point.x - resize.start.x, y: point.y - resize.start.y)
            let scale = window.backingScaleFactor
            var frame = resize.handle.resized(resize.frame, delta: delta, aspect: aspect, area: resize.area,
                                              scale: scale)
            var snappedToNative = false
            if !event.modifierFlags.contains(.shift), sourcePixels.width > 0 {
                let candidateZoom = frame.width * scale / sourcePixels.width
                let snappedZoom = snapZoomToNative(candidateZoom)
                if snappedZoom == 1 && candidateZoom != 1 {
                    let targetWidth = sourcePixels.width / scale
                    let snappedDeltaX = resize.handle.x != 0 ? (targetWidth - resize.frame.width) * resize.handle.x : 0
                    let snappedDeltaY = resize.handle.y != 0 ? ((targetWidth / aspect) - resize.frame.height) * resize.handle.y : 0
                    frame = resize.handle.resized(resize.frame, delta: NSPoint(x: snappedDeltaX, y: snappedDeltaY),
                                                  aspect: aspect, area: resize.area, scale: scale)
                }
            }
            window.setFrame(frame, display: true)
            let actualWidthPx = window.frame.width * scale
            let actualHeightPx = window.frame.height * scale
            if !event.modifierFlags.contains(.shift), sourcePixels.width > 0, sourcePixels.height > 0 {
                snappedToNative = abs(actualWidthPx - sourcePixels.width) <= 0.5 &&
                    abs(actualHeightPx - sourcePixels.height) <= 0.5
            }
            onResize?(window.frame.width, snappedToNative)
            return
        }
        guard routesInput, input.shouldForwardDrag(button: button) else { return }
        sendHeldPointer(event, motion: true)
    }

    private func up(_ event: NSEvent, button: UInt8) {
        if let panState = panningMagnification, panState.button == button {
            panningMagnification = nil
            onAdjustmentChanged?()
            if button == 2 && !panState.moved {
                onRequestContextMenu?(event)
            }
            return
        }
        if button == 1, move.moving {
            checkMoveEnd()
            return
        }
        if button == 1, resize != nil {
            resize = nil
            onAdjustmentChanged?()
            return
        }
        guard input.endMouseGesture(button: button), routesInput else { return }
        sendHeldPointer(event, motion: false)
        send(input.finishMouseModifiers())
    }

    private func sendHeldPointer(_ event: NSEvent, motion: Bool) {
        let point = convert(event.locationInWindow, from: nil)
        guard let position = videoPosition(point, in: preview.frame, aspect: aspect, clampToBounds: true) else {
            releaseInput()
            return
        }
        serial.mouse(position, buttons: input.buttons, motion: motion)
    }

    override func mouseDown(with event: NSEvent) { down(event, button: 1) }
    override func mouseDragged(with event: NSEvent) { drag(event, button: 1) }
    override func mouseUp(with event: NSEvent) { up(event, button: 1) }
    override func rightMouseDown(with event: NSEvent) { down(event, button: 2) }
    override func rightMouseDragged(with event: NSEvent) { drag(event, button: 2) }
    override func rightMouseUp(with event: NSEvent) { up(event, button: 2) }
    override func otherMouseDown(with event: NSEvent) { if event.buttonNumber == 2 { down(event, button: 4) } }
    override func otherMouseDragged(with event: NSEvent) { if event.buttonNumber == 2 { drag(event, button: 4) } }
    override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { up(event, button: 4) } }

    override func scrollWheel(with event: NSEvent) {
        guard !isSelectingRegion else { return }
        let point = convert(event.locationInWindow, from: nil)
        // Option + Scroll controls local magnification in place (1x..4x) without forwarding to target.
        if event.modifierFlags.contains(.option), bounds.contains(point), event.momentumPhase.isEmpty {
            // AppKit can lose the previous end event when the window loses focus.
            if event.phase.contains(.began) {
                magnifyScrollAccumulator = 0
                magnifyScrollReleased = false
            }
            let ended = !event.phase.intersection([.ended, .cancelled]).isEmpty
            defer {
                if ended {
                    magnifyScrollAccumulator = 0
                    magnifyScrollReleased = false
                }
            }
            let delta = Double(event.scrollingDeltaY)
            guard delta.isFinite else { return }
            let stepDirection: CGFloat
            if event.hasPreciseScrollingDeltas {
                let threshold = 24.0
                if (magnifyScrollAccumulator > 0 && delta < 0) || (magnifyScrollAccumulator < 0 && delta > 0) {
                    magnifyScrollAccumulator = 0
                }
                magnifyScrollAccumulator += delta
                guard abs(magnifyScrollAccumulator) >= threshold else { return }
                stepDirection = magnifyScrollAccumulator > 0 ? 1 : -1
                magnifyScrollAccumulator = 0
            } else {
                guard abs(delta) >= 0.1 else { return }
                stepDirection = delta > 0 ? 1 : -1
            }
            let normalized = CGPoint(x: (point.x - bounds.minX) / bounds.width,
                                     y: (point.y - bounds.minY) / bounds.height)
            hover = normalized
            if routesInput && !magnifyScrollReleased {
                releaseInput()
                magnifyScrollReleased = true
            }
            magnification.step(delta: stepDirection, around: point, in: bounds)
            applyMagnificationLayout()
            return
        }
        magnifyScrollAccumulator = 0
        magnifyScrollReleased = false
        guard routesInput else { return }
        let ended = !event.phase.intersection([.ended, .cancelled]).isEmpty
        guard bounds.contains(point), handle(at: point) == nil, !input.isActivationGesture,
              let position = videoPosition(point, in: preview.frame, aspect: aspect, clampToBounds: false) else {
            if ended { _ = input.scrollWheel(deltaY: 0, isGestureEnded: true) }
            return
        }
        let steps = input.scrollWheel(deltaY: Double(event.scrollingDeltaY), isPrecise: event.hasPreciseScrollingDeltas,
                                      isDirectionInverted: event.isDirectionInvertedFromDevice,
                                      isMomentum: !event.momentumPhase.isEmpty, isGestureEnded: ended)
        guard !steps.isEmpty else { return }
        send(input.synchronizeMouseModifiers(mouseModifiers(for: event), wheel: true))
        onManualInput?()
        for step in steps { serial.mouse(position, buttons: input.buttons, wheel: Int(step)) }
        send(input.finishMouseModifiers())
    }

    private func modifiers(_ event: NSEvent) -> HIDModifiers {
        HIDModifiers(macFlags: event.modifierFlags.rawValue)
    }

    /// Background clicks on macOS (including Computer Use non-activating clicks)
    /// often carry `.command`. Forwarding `.command` as Windows `Win` on a click
    /// emits `Win Down -> Click -> Win Up`, which pops up the Windows Start Menu.
    private func mouseModifiers(for event: NSEvent) -> HIDModifiers {
        let raw = modifiers(event)
        guard !raw.isDisjoint(with: .command) else { return raw }
        let isBackground = isBackgroundForwardingReady || !(window?.isKeyWindow == true && NSApp.isActive)
        if isBackground || input.physicalModifiers.isDisjoint(with: .command) {
            input.discardPendingCommand()
            suppressedBackgroundWinClickCount += 1
            return raw.subtracting(.command)
        }
        return raw
    }

    private func send(_ reports: [KeyboardReport]) {
        if !reports.isEmpty { onManualInput?() }
        for report in reports { serial.keyboard(report.modifiers, report.keys) }
    }

    override func flagsChanged(with event: NSEvent) {
        guard routesInput else { return }
        let allowSoloCommandTap = window?.isKeyWindow == true && NSApp.isActive
        send(input.flagsChanged(modifiers(event), keyCode: event.keyCode, allowSoloCommandTap: allowSoloCommandTap))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard routesInput else { return super.performKeyEquivalent(with: event) }
        switch InputState.keyEquivalentDecision(keyCode: event.keyCode, modifiers: modifiers(event),
                                                mode: input.mappingMode, cmdVPastesRemote: input.cmdVPastesRemote) {
        case .passToAppKit:
            input.discardPendingCommand()
            return super.performKeyEquivalent(with: event)
        case .macPaste:
            input.discardPendingCommand()
            if !event.isARepeat { paste(nil) }
        case .forwardToRemote:
            send(input.keyDown(keyCode: event.keyCode, modifiers: modifiers(event), isARepeat: event.isARepeat))
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            if isSelectingRegion || routingState == .selectingRegion {
                endRegionSelection()
                onRegionCancelled?()
                return
            }
            if routingState == .typingText {
                onCancelTyping?()
                return
            }
        }
        guard routesInput else { return }
        if event.modifierFlags.contains(.command) {
            if !performKeyEquivalent(with: event) { super.keyDown(with: event) }
            return
        }
        send(input.keyDown(keyCode: event.keyCode, modifiers: modifiers(event), isARepeat: event.isARepeat))
    }

    override func keyUp(with event: NSEvent) { _ = releaseKey(event) }

    private func releaseKey(_ event: NSEvent) -> Bool {
        guard routesInput else { return false }
        let reports = input.keyUp(keyCode: event.keyCode)
        send(reports)
        return !reports.isEmpty
    }

    @objc func paste(_ sender: Any?) {
        guard routesInput else { return }
        releaseInput()
        onPasteText?(NSPasteboard.general.string(forType: .string))
    }
}
