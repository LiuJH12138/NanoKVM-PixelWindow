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

final class PixelView: NSView {
    private let serial: KVMSerial
    private let preview: AVCaptureVideoPreviewLayer
    private var input = InputState()
    private var tracking: NSTrackingArea?
    private var keyUpMonitor: Any?
    private var backgroundKeyMonitor: Any?
    private var activation: (number: Int, timestamp: TimeInterval)?
    private var hover = CGPoint(x: 0.5, y: 0.5)
    private var magnifiedAt: CGPoint?
    private var resize: (handle: ResizeHandle, frame: NSRect, start: NSPoint, area: NSRect)?
    private var move = WindowMoveState()
    private var moveCheck: DispatchWorkItem?
    private var canvasValue = ""
    private let invisibleCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    var onPasteText: ((String?) -> Void)?
    var canDropFiles: (() -> Bool)?
    var onDropFiles: (([URL]) -> Bool)?
    var onRestore: (() -> Void)?
    var onResize: ((CGFloat) -> Void)?
    var onAdjustmentChanged: (() -> Void)?
    var onCancelTyping: (() -> Void)?
    var onActivate: (() -> Void)?
    var aspect: CGFloat = 16.0 / 9.0
    var magnified: Bool { magnifiedAt != nil }
    var isAdjustingWindow: Bool { move.moving || resize != nil }
    var resizeLocked = false {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    var allowsBackgroundInput = false
    var routingState: InputRoutingState = .waitingForVideo {
        didSet {
            guard oldValue != routingState else { return }
            if oldValue.allowsForwarding {
                releaseInput()
            } else if routesInput {
                resetLocalInput()
            }
            window?.invalidateCursorRects(for: self)
        }
    }
    var routesInput: Bool { routingState.allowsForwarding }
    private var edgesEnabled: Bool { !(resizeLocked && routesInput) }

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
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("kvm.canvas")
        setAccessibilityLabel("NanoKVM 被控画面")
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let keyUpMonitor { NSEvent.removeMonitor(keyUpMonitor) }
        if let backgroundKeyMonitor { NSEvent.removeMonitor(backgroundKeyMonitor) }
    }

    func updateAccessibilityValue(_ value: String) {
        guard value != canvasValue else { return }
        canvasValue = value
        setAccessibilityValue(value)
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyUpMonitor { NSEvent.removeMonitor(keyUpMonitor) }
        if let backgroundKeyMonitor { NSEvent.removeMonitor(backgroundKeyMonitor) }
        keyUpMonitor = nil
        backgroundKeyMonitor = nil
        guard window != nil else { return }
        // AppKit may consume keyUp for a key equivalent while Command remains held.
        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            guard let self, event.modifierFlags.contains(.command),
                  event.window == nil || event.window === self.window, self.releaseKey(event) else { return event }
            return nil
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
    }

    func releaseInput() {
        resetLocalInput()
        serial.resetInput()
    }

    // A sheet or deactivation may take the mouse-up away from the canvas.
    func cancelAdjustment() {
        resize = nil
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
        preview.frame = videoViewport(in: bounds, magnifiedAt: magnifiedAt)
        preview.magnificationFilter = magnified ? .nearest : .linear
        preview.contentsScale = window?.backingScaleFactor ?? 1
        CATransaction.commit()
        window?.invalidateCursorRects(for: self)
    }

    func toggleMagnification() {
        if routesInput { releaseInput() }
        magnifiedAt = magnified ? nil : hover
        needsLayout = true
        layoutSubtreeIfNeeded()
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
        if routesInput {
            let inset = edgesEnabled ? ResizeHandle.inset : 0
            addCursorRect(bounds.insetBy(dx: inset, dy: inset), cursor: invisibleCursor)
        }
        if edgesEnabled {
            for (handle, rect) in ResizeHandle.zones(in: bounds) { addCursorRect(rect, cursor: handle.cursor) }
        }
    }

    private func handle(at point: NSPoint, activating: Bool = false) -> ResizeHandle? {
        guard edgesEnabled || activating else { return nil }
        return ResizeHandle.zones(in: bounds).first { $0.1.contains(point) }?.0
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point), handle(at: point) == nil, !input.isActivationGesture,
              let position = videoPosition(point, in: preview.frame, aspect: aspect, clampToBounds: false) else { return }
        hover = CGPoint(x: (point.x - bounds.minX) / bounds.width, y: (point.y - bounds.minY) / bounds.height)
        if routesInput { serial.mouse(position, buttons: input.buttons, motion: true) }
    }

    private func down(_ event: NSEvent, button: UInt8) {
        guard let window, window.attachedSheet == nil else { return }
        let backgroundReady = allowsBackgroundInput && routesInput && window.isVisible && !window.isMiniaturized
        let activating = !backgroundReady && (!window.isKeyWindow || window.firstResponder !== self || !NSApp.isActive ||
            (activation?.number == event.eventNumber && activation?.timestamp == event.timestamp))
        activation = nil
        let point = convert(event.locationInWindow, from: nil)
        let edge = handle(at: point, activating: activating)
        if activating {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(self)
        }
        // Local gestures remain available on the click that activates this window.
        if button == 1 && event.modifierFlags.contains(.option) {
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
        send(input.synchronizeMouseModifiers(modifiers(event)))
        serial.mouse(position, buttons: input.buttons)
    }

    private func drag(_ event: NSEvent, button: UInt8) {
        if button == 1, let resize, let window {
            let point = window.convertPoint(toScreen: event.locationInWindow)
            let delta = NSPoint(x: point.x - resize.start.x, y: point.y - resize.start.y)
            let frame = resize.handle.resized(resize.frame, delta: delta, aspect: aspect, area: resize.area,
                                              scale: window.backingScaleFactor)
            window.setFrame(frame, display: true)
            onResize?(window.frame.width)
            return
        }
        guard routesInput, input.shouldForwardDrag(button: button) else { return }
        sendHeldPointer(event, motion: true)
    }

    private func up(_ event: NSEvent, button: UInt8) {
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
        guard routesInput else { return }
        let point = convert(event.locationInWindow, from: nil)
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
        send(input.synchronizeMouseModifiers(modifiers(event), wheel: true))
        for step in steps { serial.mouse(position, buttons: input.buttons, wheel: Int(step)) }
        send(input.finishMouseModifiers())
    }

    private func modifiers(_ event: NSEvent) -> HIDModifiers {
        HIDModifiers(macFlags: event.modifierFlags.rawValue)
    }

    private func send(_ reports: [KeyboardReport]) {
        for report in reports { serial.keyboard(report.modifiers, report.keys) }
    }

    override func flagsChanged(with event: NSEvent) {
        guard routesInput else { return }
        send(input.flagsChanged(modifiers(event), keyCode: event.keyCode))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard routesInput else { return super.performKeyEquivalent(with: event) }
        switch InputState.keyEquivalentDecision(keyCode: event.keyCode, modifiers: modifiers(event)) {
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
        if event.keyCode == 53, routingState == .typingText {
            onCancelTyping?()
            return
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
