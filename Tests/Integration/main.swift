import AppKit
import AVFoundation
import Darwin
import Foundation

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String, line: Int = #line) { description = "Integration:\(line) \(message)" }
}

private func check(_ condition: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String,
                   line: Int = #line) throws {
    guard try condition() else { throw Failure(message(), line: line) }
}

private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

// KVMSerial delivers completions on main. Pump it even when waiting for a blocked descriptor.
private func wait(_ message: String, timeout: TimeInterval = 0.8, line: Int = #line,
                  until done: () throws -> Bool) throws {
    let deadline = uptime + timeout
    while try !done() {
        guard uptime < deadline else { throw Failure("timeout: \(message)", line: line) }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
    }
}

private func frame(_ command: UInt8, _ data: [UInt8]) -> [UInt8] {
    var bytes: [UInt8] = [0x57, 0xAB, 0, command, UInt8(data.count)] + data
    bytes.append(bytes.reduce(0, &+))
    return bytes
}

private func keyboard(_ modifier: UInt8 = 0, _ key: UInt8 = 0) -> [UInt8] {
    frame(2, [modifier, 0, key, 0, 0, 0, 0, 0])
}

private func mouse(_ buttons: UInt8 = 0, x: UInt16 = 2048, y: UInt16 = 2048, wheel: Int8 = 0) -> [UInt8] {
    frame(4, [2, buttons, UInt8(x & 255), UInt8(x >> 8), UInt8(y & 255), UInt8(y >> 8), UInt8(bitPattern: wheel)])
}

private let keyACK = frame(0x82, [0])
private let mouseACK = frame(0x84, [0])

/// Substitute only discovery. Selection, hotplug delays, opening, HID and
/// teardown still run through the production serial driver and an actual PTY.
private final class VirtualPorts {
    private let lock = NSLock()
    private var paths: [String] = []
    private var notify: (() -> Void)?

    var discovery: SerialDiscovery {
        SerialDiscovery(available: { [self] in lock.withLock { paths } }, observe: { [self] queue, handler in
            lock.withLock { notify = { queue.async { handler() } } }
            return { [self] in lock.withLock { notify = nil } }
        })
    }

    func replace(_ paths: [String]) {
        lock.withLock { self.paths = paths; notify?() }
    }
}

/// Only pass a newly allocated PTY to openPort. Never select, enumerate or monitor hardware.
private final class Peer {
    private var master: Int32 = -1
    private var slave: Int32 = -1
    private var buffer: [UInt8] = []
    private(set) var path = ""

    init(_ serial: KVMSerial, keepSlave: Bool = false, videoLive: Bool = true) throws {
        guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw Failure("openpty: \(errno)") }
        guard let path = ttyname(slave), fcntl(master, F_SETFL, O_NONBLOCK) == 0,
              fcntl(slave, F_SETFL, O_NONBLOCK) == 0 else { throw Failure("PTY setup: \(errno)") }
        self.path = String(cString: path)
        if videoLive { serial.setVideoLive(true) }
        serial.openPort(self.path)
        if !keepSlave { close(slave); slave = -1 }
    }

    func unplug() {
        if master >= 0 { close(master); master = -1 }
        if slave >= 0 { close(slave); slave = -1 }
    }

    deinit { unplug() }

    private func readAvailable() throws {
        var chunk = [UInt8](repeating: 0, count: 8192)
        let count = chunk.withUnsafeMutableBytes { Darwin.read(master, $0.baseAddress!, $0.count) }
        if count > 0 {
            buffer += chunk.prefix(count)
        } else if count < 0 && errno != EAGAIN && errno != EINTR {
            throw Failure("PTY read: \(errno)")
        }
    }

    func expect(_ expected: [UInt8], line: Int = #line) throws {
        try wait("wire frame \(expected)", line: line) {
            try readAvailable()
            return buffer.count >= expected.count
        }
        try check(buffer.prefix(expected.count).elementsEqual(expected),
                  "expected \(expected), got \(buffer.prefix(expected.count))", line: line)
        buffer.removeFirst(expected.count)
    }

    func expectQuiet(for duration: TimeInterval, line: Int = #line) throws {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: duration))
        try readAvailable()
        try check(buffer.isEmpty, "unexpected bytes \(buffer.prefix(24))", line: line)
    }

    func send(_ bytes: [UInt8]) throws {
        let count = bytes.withUnsafeBytes { Darwin.write(master, $0.baseAddress!, $0.count) }
        try check(count == bytes.count, "PTY reply: \(count)/\(bytes.count), errno \(errno)")
    }

    func replyInfo(attached: Bool, leds: UInt8 = 0, split: Bool = false) throws {
        let info = frame(0x81, [0x30, attached ? 1 : 0, leds, 0, 0, 0, 0, 0])
        if split {
            try send(Array(info.prefix(5)))
            try expectQuiet(for: 0.006)
            try send(Array(info.dropFirst(5)))
        } else {
            try send(info)
        }
    }

    func neutralize(_ serial: KVMSerial, x: UInt16 = 2048, y: UInt16 = 2048) throws {
        try expect(keyboard())
        try check(!serial.ready, "ready before keyboard release")
        try send(keyACK)
        try expect(mouse(x: x, y: y))
        try check(!serial.ready, "ready before mouse release")
        try send(mouseACK)
        try wait("verified and neutral") { serial.ready }
    }

    func handshake(_ serial: KVMSerial, leds: UInt8 = 1, x: UInt16 = 2048, y: UInt16 = 2048) throws {
        try expect(frame(1, []))
        try check(serial.snapshot.phase == .verifying, "HID before chip verification")
        try replyInfo(attached: true, leds: leds, split: true)
        try neutralize(serial, x: x, y: y)
        try check(serial.snapshot.targetAttached && serial.snapshot.leds == KeyboardLEDs(raw: leds), "target/LEDs")
    }

    func releases(x: UInt16 = 2048, y: UInt16 = 2048, line: Int = #line) throws {
        try expect(keyboard(), line: line)
        try send(keyACK)
        try expect(mouse(x: x, y: y), line: line)
        try send(mouseACK)
    }

    func typingPreflight(leds: UInt8 = 0) throws {
        try releases()
        try expect(frame(1, []))
        try replyInfo(attached: true, leds: leds)
    }

    // Keep the slave allocated by openpty to saturate the driver's *outgoing* queue.
    func fillUntilBlocked() throws -> Int {
        let padding = [UInt8](repeating: 0xA5, count: 4096)
        var total = 0
        while total < 8 << 20 {
            let n = padding.withUnsafeBytes { Darwin.write(slave, $0.baseAddress!, $0.count) }
            if n > 0 { total += n; continue }
            if n < 0 && errno == EINTR { continue }
            try check(n == -1 && errno == EAGAIN && total > 0, "expected EAGAIN, got \(n) errno \(errno)")
            return total
        }
        throw Failure("PTY failed to apply backpressure")
    }

    func drainPadding(_ count: Int) throws {
        try wait("drain PTY") {
            try readAvailable()
            return buffer.count >= count
        }
        try check(buffer.prefix(count).allSatisfy { $0 == 0xA5 }, "corrupt backpressure padding")
        buffer.removeFirst(count)
    }
}

@main
enum IntegrationChecks {
    static func main() throws {
        setbuf(stdout, nil)
        let start = uptime
        try pairedHotplug()
        try videoPermission()
        try overflowWarning()
        try acknowledgements()
        try gracefulClose()
        try lostPressACK()
        try stalledClose()
        try targetRecovery()
        try backpressure()
        try switchPorts()
        try samePathReconnect()
        try reconnect()
        try typing()
        try typingMultiline()
        try typingInterlocks()
        try typingNegativeReply()
        try MainActor.assumeIsolated { try exitTimeout() }
        try transfers()
        try MainActor.assumeIsolated { try canvasInput() }
        try automationMouseWireFrames()
        try typingAltGBKAndFastBatchedLEDs()
        try MainActor.assumeIsolated { try AudioLifecycleChecks.runAll() }
        print(String(format: "Integration checks passed in %.3f s", uptime - start))
    }

    // A visible-to-routing window without ordering anything onscreen or activating the app.
    private final class BackgroundWindow: NSWindow {
        override var isVisible: Bool { true }
    }

    @MainActor private static func canvasInput() throws {
        _ = NSApplication.shared
        let serial = KVMSerial(discovery: VirtualPorts().discovery)
        let peer = try Peer(serial)
        try peer.handshake(serial)
        let rect = NSRect(x: 0, y: 0, width: 640, height: 360)
        let window = BackgroundWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let canvas = PixelView(session: AVCaptureSession(), serial: serial)
        window.contentView = canvas
        canvas.allowsBackgroundInput = true
        canvas.updateTrackingAreas()
        try check(canvas.trackingAreas.contains { $0.options.contains([.mouseMoved, .activeInKeyWindow]) } &&
                  !canvas.trackingAreas.contains { $0.options.contains([.mouseMoved, .activeAlways]) }, "background hover area")
        canvas.setMagnificationScale(2)
        canvas.routingState = .forwarding
        canvas.onAdjustmentChanged = { [weak canvas] in
            guard let canvas else { return }
            canvas.routingState = canvas.isAdjustingWindow ? .resizeMode : .forwarding
        }
        func event(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = [], dx: CGFloat = 0) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: 320 + dx, y: 180), modifierFlags: flags,
                               timestamp: uptime, windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                               clickCount: 1, pressure: 1)!
        }
        canvas.mouseMoved(with: event(.mouseMoved, dx: 80))
        try peer.expectQuiet(for: 0.04)
        canvas.mouseDown(with: event(.leftMouseDown))
        try peer.expect(mouse(1))
        try peer.send(mouseACK)
        canvas.rightMouseDown(with: event(.rightMouseDown, .option))
        try check(canvas.isAdjustingWindow && !canvas.routesInput && canvas.input.buttons == 0, "pan kept remote press")
        canvas.mouseDragged(with: event(.leftMouseDragged, dx: 30))
        canvas.mouseUp(with: event(.leftMouseUp))
        try check(canvas.isAdjustingWindow, "unrelated release ended pan")
        try peer.releases()
        // A reset keeps the port ready. Until the mouse ACK arrives another
        // reset can legitimately share this pair instead of emitting a new one.
        try wait("neutral after pan") { serial.snapshot.lastReleaseConfirmed == true }
        canvas.rightMouseDragged(with: event(.rightMouseDragged, .option, dx: 20))
        canvas.rightMouseUp(with: event(.rightMouseUp))
        try check(!canvas.isAdjustingWindow && canvas.routesInput && canvas.input.buttons == 0, "pan failed to end")
        canvas.mouseDown(with: event(.leftMouseDown, [.option, .shift]))
        canvas.rightMouseUp(with: event(.rightMouseUp))
        try check(canvas.isAdjustingWindow, "wrong button cancelled left pan")
        canvas.cancelAdjustment()
        try check(!canvas.isAdjustingWindow && canvas.input.buttons == 0, "cancel stuck")
        try peer.releases()
        try wait("neutral after cancel") { serial.snapshot.lastReleaseConfirmed == true }
        canvas.routingState = .forwarding
        canvas.cmdVPastesRemote = true
        try peer.releases()
        try wait("neutral after remap") { serial.snapshot.lastReleaseConfirmed == true }
        func key(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: .command, timestamp: uptime,
                             windowNumber: window.windowNumber, context: nil, characters: "v",
                             charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9)!
        }
        // Independent of keys the user happens to hold on the physical Mac.
        canvas.flagsChanged(with: NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: [],
            timestamp: uptime, windowNumber: window.windowNumber, context: nil, characters: "",
            charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55)!)
        try check(canvas.performKeyEquivalent(with: key(.keyDown)), "remote paste ignored")
        canvas.keyUp(with: key(.keyUp))
        for packet in [keyboard(1), keyboard(1, 25), keyboard()] {
            try peer.expect(packet)
            try peer.send(keyACK)
        }
        try peer.expectQuiet(for: 0.04)
        print("PASS background hover isolation, pan button ownership, neutral PTY releases and remote Ctrl+V")

        let snapshot = CaptureSnapshot(state: .live(rect.size), generation: 17, activeDeviceUniqueID: "A", message: "")
        let source = VideoSource(snapshot)!
        let image = CGContext(data: nil, width: 16, height: 9, bitsPerComponent: 8, bytesPerRow: 64,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        var screen = ScreenSession()
        let request = screen.beginFreeze(source)!
        canvas.routingState = screen.pause ?? .forwarding
        try peer.releases()
        try wait("freeze release") { serial.snapshot.lastReleaseConfirmed == true }
        canvas.mouseDragged(with: event(.leftMouseDragged))
        canvas.mouseUp(with: event(.leftMouseUp))
        canvas.keyDown(with: key(.keyDown))
        try peer.expectQuiet(for: 0.04)
        try check(screen.receive(image, for: request), "freeze completion")
        canvas.setFrozenImage(screen.image)
        let ocr = screen.beginOCR(source, changeCount: 7)
        _ = screen.beginSelection(ocr)
        canvas.routingState = screen.pause ?? .forwarding
        canvas.beginRegionSelection(frozenImage: image)
        canvas.onRegionCancelled = { [weak canvas] in
            _ = screen.endSelection(cancel: true)
            canvas?.setFrozenImage(screen.image)
            canvas?.routingState = screen.pause ?? .forwarding
        }
        canvas.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: uptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53)!)
        try check(canvas.isFrozen && !canvas.isSelectingRegion && !canvas.routesInput, "Esc restored forwarding")
        canvas.keyDown(with: key(.keyDown))
        canvas.mouseDragged(with: event(.leftMouseDragged))
        canvas.mouseUp(with: event(.leftMouseUp))
        try peer.expectQuiet(for: 0.04)
        screen.invalidate()
        canvas.endRegionSelection()
        canvas.setFrozenImage(screen.image)
        canvas.routingState = .waitingForVideo
        try check(!canvas.isFrozen && !screen.accepts(ocr, video: snapshot, exiting: false), "stale frame or OCR")
        print("PASS freeze wait blocks HID, Esc restores user freeze, offline invalidates frame and OCR")

        // The live source changed shape while the square frame remained frozen.
        canvas.resetMagnification()
        let square = image.cropping(to: CGRect(x: 0, y: 0, width: 9, height: 9))!
        var selection: RegionSelectionResult?
        canvas.onRegionSelected = { selection = $0 }
        canvas.aspect = 1
        canvas.beginRegionSelection(frozenImage: square)
        canvas.aspect = 16.0 / 9.0
        let overlay = canvas.subviews.last!
        func dragEvent(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                               timestamp: uptime, windowNumber: window.windowNumber, context: nil,
                               eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        overlay.mouseDown(with: dragEvent(.leftMouseDown, x: 10, y: 50))
        overlay.mouseDragged(with: dragEvent(.leftMouseDragged, x: 80, y: 120))
        overlay.mouseUp(with: dragEvent(.leftMouseUp, x: 80, y: 120))
        try check(selection == .invalid && !canvas.isSelectingRegion, "black bar accepted after format change")
        canvas.setFrozenImage(nil)

        // Send directly to the view. Never post generated events to the system.
        func scroll(_ phase: Int64) -> NSEvent {
            let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0)!
            cg.flags = .maskAlternate
            cg.location = CGPoint(x: 320, y: (NSScreen.screens.first?.frame.height ?? 720) - 180)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            return NSEvent(cgEvent: cg)!
        }
        let changed = scroll(2), began = scroll(1)
        for _ in 0..<23 { canvas.scrollWheel(with: changed) }
        canvas.scrollWheel(with: began) // Previous gesture lost its end event.
        try check(canvas.magnificationScale == 1, "zoom accumulated across gestures")
        for _ in 0..<23 { canvas.scrollWheel(with: changed) }
        try check(canvas.magnificationScale == 1.5, "precise zoom threshold")
        print("PASS frozen aspect rejects black bars, interrupted Option scroll resets its threshold")
    }

    private static func automationMouseWireFrames() throws {
        let serial = KVMSerial(discovery: VirtualPorts().discovery)
        let peer = try Peer(serial)
        defer { peer.unplug() }
        try peer.handshake(serial)

        // Default lastPointer before any mouse input is screen center (2048, 2048).
        try check(serial.lastPointer == AbsoluteMouseReport(x: 2048, y: 2048, buttons: 0), "initial lastPointer not center")

        // Ctrl+Left click at pixel (480, 270) on 1920x1080 -> HID (1024, 1024).
        let pt = try AutomationProtocol.resolveMouseCoordinate(x: 480, y: 270, normalized: false, videoWidth: 1920, videoHeight: 1080).get()
        let mods = try AutomationProtocol.parseMouseModifiers(["ctrl"]).get()
        let clickSteps = try AutomationProtocol.buildClickSteps(at: pt, button: .left, count: 1, modifiers: mods).get()
        for step in clickSteps {
            switch step {
            case .keyboard(let report):
                serial.keyboard(report.modifiers, report.keys)
            case .mouse(let report, let motion):
                serial.sendMouseReport(report, motion: motion)
            case .delayMs:
                break
            }
        }
        try peer.expect(keyboard(1, 0))
        try peer.send(keyACK)
        try peer.expect(mouse(0, x: 1024, y: 1024))
        try peer.send(mouseACK)
        try peer.expect(mouse(1, x: 1024, y: 1024))
        try peer.send(mouseACK)
        try peer.expect(mouse(0, x: 1024, y: 1024))
        try peer.send(mouseACK)
        try peer.expect(keyboard(0, 0))
        try peer.send(keyACK)
        try wait("click wire drain") { serial.snapshot.queuedFrames == 0 }
        try check(serial.lastPointer == AbsoluteMouseReport(x: 1024, y: 1024, buttons: 0),
                  "lastPointer not updated after click: \(serial.lastPointer)")

        // Coordinate-less scroll reuses lastPointer (1024, 1024) and sends negative wheel byte.
        let current = serial.lastPointer
        let scrollPoint = AutomationMousePoint(
            normX: Double(current.x) / 4095.0, normY: Double(current.y) / 4095.0,
            hidX: current.x, hidY: current.y
        )
        let scrollSteps = try AutomationProtocol.buildScrollSteps(at: scrollPoint, moveFirst: false, delta: -3, repeatCount: 1).get()
        for step in scrollSteps {
            if case .mouse(let report, let motion) = step { serial.sendMouseReport(report, motion: motion) }
        }
        try peer.expect(mouse(0, x: 1024, y: 1024, wheel: -3))
        try peer.send(mouseACK)
        try wait("scroll wire drain") { serial.snapshot.queuedFrames == 0 }
        print("PASS automation Ctrl+click & coordinate-less scroll CH9329 wire sequence")
    }

    private static func typingAltGBKAndFastBatchedLEDs() throws {
        let serial = KVMSerial(discovery: VirtualPorts().discovery)
        let peer = try Peer(serial)
        defer { peer.unplug() }
        // Start with NumLock OFF (leds == 0) to verify auto-enable + restore around Alt+GBK.
        try peer.handshake(serial, leds: 0)

        var result: TextTypingResult?
        serial.startTypingASCII("中", allowMultiline: false, ledCheckInterval: 16, coalesceShift: true, mode: .altGBK,
                                onProgress: { _ in }, onComplete: { result = $0 })
        try peer.typingPreflight(leds: 0)
        // Auto-toggle NumLock ON before Alt+Keypad sequence.
        try peer.expect(keyboard(0, 83))
        try peer.send(keyACK)
        try peer.expect(keyboard(0, 0))
        try peer.send(keyACK)
        try peer.expect(frame(1, []))
        try peer.replyInfo(attached: true, leds: 1) // NumLock now ON

        // Alt+Keypad 54992 -> usages [93, 92, 97, 97, 90].
        let alt: UInt8 = HIDModifiers.leftOption.rawValue
        try peer.expect(keyboard(alt, 0))
        try peer.send(keyACK)
        for usage: UInt8 in [93, 92, 97, 97, 90] {
            try peer.expect(keyboard(alt, usage))
            try peer.send(keyACK)
            try peer.expect(keyboard(alt, 0))
            try peer.send(keyACK)
        }
        try peer.expect(keyboard(0, 0))
        try peer.send(keyACK)

        // Auto-restore NumLock OFF after completion, then final probe.
        try peer.expect(keyboard(0, 83))
        try peer.send(keyACK)
        try peer.expect(keyboard(0, 0))
        try peer.send(keyACK)
        try peer.expect(frame(1, []))
        try peer.replyInfo(attached: true, leds: 0)
        try wait("alt-gbk completed") { result != nil }
        try check(result == .completed(TextTypingProgress(confirmedCount: 1, totalCount: 1, uncertainInFlight: false)),
                  "alt-gbk result wrong: \(String(describing: result))")

        // Verify batched LED check + consecutive Shift coalescing on "ABC" (no per-char GET_INFO probes!).
        result = nil
        serial.startTypingASCII("ABC", allowMultiline: false, ledCheckInterval: 16, coalesceShift: true, mode: .ascii,
                                onProgress: { _ in }, onComplete: { result = $0 })
        try peer.typingPreflight(leds: 0)
        let s: UInt8 = HIDModifiers.leftShift.rawValue
        for packet in [
            keyboard(s, 0),
            keyboard(s, 4), keyboard(s, 0),
            keyboard(s, 5), keyboard(s, 0),
            keyboard(s, 6), keyboard(0, 0)
        ] {
            try peer.expect(packet)
            try peer.send(keyACK)
        }
        try peer.expect(frame(1, []))
        try peer.replyInfo(attached: true, leds: 0)
        try wait("fast coalesced typing completed") { result != nil }
        try check(result == .completed(TextTypingProgress(confirmedCount: 3, totalCount: 3, uncertainInFlight: false)),
                  "fast coalesced typing failed: \(String(describing: result))")
        print("PASS Alt+GBK auto-NumLock toggle/restore and fast batched-LED coalesced-Shift typing")
    }

    private static func pairedHotplug() throws {
        let ports = VirtualPorts()
        let serial = KVMSerial(discovery: ports.discovery)
        let a = try Peer(serial, keepSlave: true, videoLive: false)
        let b = try Peer(serial, keepSlave: true, videoLive: false)
        defer { serial.stopHotplugMonitor(); a.unplug(); b.unplug() }
        let signal = CaptureLiveSignal()
        var pairing = VideoSerialPairing(saved: ["A": a.path])
        func show(_ id: String, generation: UInt64, live: Bool = true) -> CaptureSnapshot {
            let state: CaptureState = live ? .live(CGSize(width: 1280, height: 720)) : .waitingForFirstFrame
            let video = CaptureSnapshot(state: state, generation: generation, activeDeviceUniqueID: id, message: "")
            signal.publish(video) { if !$0 { serial.setVideoLive(false) } }
            pairing.observe(video)
            pairing.connect(video, signal: signal, serial: serial)
            return video
        }
        serial.startHotplugMonitor()
        _ = serial.snapshot // Monitor installation is queued.
        ports.replace([a.path, b.path])
        _ = show("A", generation: 1, live: false)
        try a.expectQuiet(for: 0.55)
        try check(!serial.snapshot.autoConnectEnabled && !serial.connected, "hotplug connected before first frame")
        let first = show("A", generation: 1)
        try a.handshake(serial)
        try check(pairing.matches(first, activePath: serial.snapshot.activePath), "wrong serial on first frame")
        serial.keyboard(0, [4])
        try a.expect(keyboard(0, 4))
        try a.send(keyACK)
        let second = show("B", generation: 2)
        try a.releases()
        try wait("old device retired") { !serial.connected }
        ports.replace([])
        ports.replace([a.path, b.path])
        serial.sendSpecialCombo(.winL)
        serial.mouse(.zero, buttons: 1)
        serial.keyboard(0, [5])
        var refusal: TextTypingResult?
        serial.startTypingASCII("a", onProgress: { _ in }, onComplete: { refusal = $0 })
        try wait("unpaired typing refusal") { refusal != nil }
        guard case .failed = refusal else { throw Failure("unpaired typing did not fail") }
        try a.expectQuiet(for: 0.55)
        try b.expectQuiet(for: 0.01)
        try check(!serial.snapshot.autoConnectEnabled && !serial.connected, "unpaired device auto-connected")
        guard let choice = VideoSerialPairing.Choice(video: second, path: b.path),
              pairing.confirm(choice, for: second) else { throw Failure("could not confirm B") }
        pairing.connect(second, signal: signal, serial: serial, force: true)
        try b.handshake(serial)
        try check(serial.snapshot.activePath == b.path, "explicit pairing opened wrong port")
        ports.replace([])
        try wait("serial hot unplug") { !serial.connected }
        ports.replace([a.path, b.path])
        try b.handshake(serial)
        try check(serial.snapshot.activePath == b.path, "hot reconnect changed serial path")
        _ = show("A", generation: 3)
        try b.releases()
        try a.handshake(serial)
        try check(serial.snapshot.activePath == a.path, "switch back did not restore A")
        print("PASS paired hotplug, first-frame gate, unpaired A/B switch blocks all input, switch back")
    }

    private static func videoPermission() throws {
        let serial = KVMSerial()
        let peer = try Peer(serial, keepSlave: true, videoLive: false)
        defer { peer.unplug() }
        try check(!serial.snapshot.autoConnectEnabled && !serial.connected, "opened before video")
        serial.setAutoConnectEnabled(true)
        try check(!serial.snapshot.autoConnectEnabled, "hotplug armed without a live frame")
        serial.keyboard(0, [4])
        serial.mouse(.zero, buttons: 1)
        serial.sendSpecialCombo(.winL)
        try peer.expectQuiet(for: 0.035)
        serial.setVideoLive(true)
        serial.setAutoConnectEnabled(true)
        try check(serial.snapshot.autoConnectEnabled, "live pairing did not arm monitor")
        serial.openPort(peer.path)
        try peer.handshake(serial)
        var result: TextTypingResult?
        serial.startTypingASCII("abc", onProgress: { _ in }, onComplete: { result = $0 })
        try peer.typingPreflight()
        try peer.expect(keyboard(0, 4))
        // Do not pump the main queue while the capture queue revokes permission.
        let revoked = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { serial.setVideoLive(false); revoked.signal() }
        try check(revoked.wait(timeout: .now() + 1) == .success, "video revocation blocked on main")
        try peer.send(keyACK)
        serial.keyboard(0, [6])
        serial.mouse(.zero, buttons: 1)
        serial.sendSpecialCombo(.winL)
        Thread.sleep(forTimeInterval: 0.045)
        try check(serial.snapshot.phase == .closing && !serial.snapshot.autoConnectEnabled,
                  "serial driver waited for main to revoke typing")
        try peer.releases()
        try wait("video revoked") { result != nil && !serial.connected }
        guard case .failed(let progress, let reason) = result, progress.confirmedCount == 0,
              progress.uncertainInFlight, reason.contains("画面") else {
            throw Failure("typing did not stop on video loss: \(String(describing: result))")
        }
        serial.openPort(peer.path)
        try peer.expectQuiet(for: 0.035)
        try check(!serial.connected, "offline reconnect accepted")
        print("PASS video gate, immediate capture-thread revocation and no offline HID")
    }

    private static func overflowWarning() throws {
        let serial = KVMSerial()
        let peer = try Peer(serial)
        defer { peer.unplug() }
        try peer.handshake(serial)
        serial.keyboard(0, [4])
        try peer.expect(keyboard(0, 4))
        for index in 0...512 { serial.keyboard(0, index.isMultiple(of: 2) ? [] : [4]) }
        try check(serial.snapshot.lastInputWarning != nil && !serial.ready, "overflow did not revoke input")
        try peer.send(keyACK)
        try peer.releases()
        try wait("overflow recovery") { serial.ready }
        serial.mouse(.zero, buttons: 0, motion: true)
        try peer.expect(mouse(x: 0, y: 0))
        try peer.send(mouseACK)
        try wait("motion ACK") { serial.snapshot.queuedFrames == 0 }
        try check(serial.snapshot.lastInputWarning?.contains("积压") == true, "motion hid overflow")
        serial.clearInputWarning()
        try check(serial.snapshot.lastInputWarning == nil, "explicit warning acknowledgement ignored")
        print("PASS input overflow warning survives normal motion until acknowledgement")
    }

    private static func acknowledgements() throws {
        let serial = KVMSerial()
        let peer = try Peer(serial)
        try peer.handshake(serial)
        serial.keyboard(8, [21])
        serial.keyboard(0, [])
        serial.keyboard(0, [4])
        try peer.expect(keyboard(8, 21))
        try peer.send(Array(keyACK.prefix(4)))
        try peer.expectQuiet(for: 0.032)
        // A duplicate and a partial next ACK in the same read cannot free the next frame.
        try peer.send(Array(keyACK.dropFirst(4)) + keyACK + keyACK.prefix(3))
        try peer.expect(keyboard())
        try peer.send(Array(keyACK.dropFirst(3)))
        try peer.expectQuiet(for: 0.040)
        try check(serial.snapshot.queuedFrames == 2, "duplicate ACK advanced the queue")
        try peer.send(keyACK)
        try peer.expect(keyboard(0, 4))
        serial.keyboard(0, [5])
        try peer.send(frame(0xC2, [3]))
        try wait("C2 disconnect") { !serial.connected }
        try check(serial.error.contains("错误 3") && serial.snapshot.queuedFrames == 0, "negative ACK \(serial.error)")
        print("PASS openpty handshake, split and duplicate ACK, C2 rejection")
    }

    private static func gracefulClose() throws {
        let serial = KVMSerial()
        let peer = try Peer(serial)
        defer { peer.unplug() }
        try peer.handshake(serial)
        serial.keyboard(2, [4])
        serial.mouse(CGPoint(x: 0.25, y: 0.75), buttons: 1)
        try peer.expect(keyboard(2, 4))
        try peer.send(keyACK)
        try peer.expect(mouse(1, x: 1024, y: 3071))
        var confirmed: Bool?
        serial.releaseAndClose(timeout: 0.35) { confirmed = $0 }
        try peer.send(mouseACK)
        try peer.expect(keyboard())
        try check(confirmed == nil, "closed before keyboard release ACK")
        try peer.send(keyACK)
        try peer.expect(mouse(0, x: 1024, y: 3071))
        try check(confirmed == nil, "closed before mouse release ACK")
        try peer.send(mouseACK)
        try wait("graceful close") { confirmed != nil }
        try check(confirmed == true, "clean release not acknowledged")
        try check(serial.snapshot.phase == .disconnected && serial.error.isEmpty, "unclean close \(serial.error)")
        print("PASS graceful close received and acknowledged both releases at last pointer")
    }

    private static func lostPressACK() throws {
        for closing in [false, true] {
            let serial = KVMSerial()
            let peer = try Peer(serial, keepSlave: true)
            defer { peer.unplug() }
            try peer.handshake(serial)
            var result: TextTypingResult?
            serial.startTypingASCII("ab", onProgress: { _ in }, onComplete: { result = $0 })
            try peer.typingPreflight()
            try peer.expect(keyboard(0, 4))
            let start = uptime
            var confirmations: [Bool] = []
            if closing { serial.releaseAndClose { confirmations.append($0) } }
            else { serial.cancelTyping() }
            // Lose the keyDown ACK and, on close, the neutral keyboard ACK too.
            try peer.expect(keyboard())
            if !closing { try peer.send(keyACK) }
            try peer.expect(mouse())
            try check(uptime - start < 0.35, "neutral mouse missed the close window")
            try peer.send(mouseACK)
            try wait("uncertain release result") { !serial.connected && result != nil && (!closing || !confirmations.isEmpty) }
            guard case .cancelled(let progress) = result, progress.confirmedCount == 0, progress.uncertainInFlight else {
                throw Failure("lost-ACK cancellation progress \(String(describing: result))")
            }
            try check(serial.snapshot.lastReleaseConfirmed == false && confirmations == (closing ? [false] : []),
                      "ambiguous ACK credited as successful release")
        }
        print("PASS lost keyDown ACK on cancel and close, both neutral reports, unconfirmed callback")
    }

    private static func stalledClose() throws {
        let serial = KVMSerial()
        let peer = try Peer(serial)
        defer { peer.unplug() }
        try peer.handshake(serial)
        var elapsed: TimeInterval?
        let start = uptime
        // A deliberately oversized request must still hit the 350 ms cap, before the 500 ms watchdog.
        serial.releaseAndClose(timeout: 5) { elapsed = uptime - start }
        try peer.expect(keyboard())
        try wait("bounded close") { elapsed != nil }
        guard let elapsed else { throw Failure("missing close completion") }
        try check(SerialMachine.closeLimitNs == 350_000_000 && serial.error.contains("关闭超时"), serial.error)
        // Allow main-queue delivery and descriptor cancellation after the exact driver deadline.
        try check((0.33...0.425).contains(elapsed), "unexpected close time \(elapsed)")
        print(String(format: "PASS 350 ms close limit (callback %.1f ms)", elapsed * 1000))
    }

    private static func targetRecovery() throws {
        let serial = KVMSerial()
        let peer = try Peer(serial)
        try peer.handshake(serial)
        let generation = serial.snapshot.generation
        try peer.expect(frame(1, []))
        try peer.replyInfo(attached: false)
        try wait("target removal") { serial.snapshot.phase == .waitingForTarget }
        serial.keyboard(0, [4])
        serial.mouse(.zero, buttons: 1)
        try peer.expect(frame(1, []))
        try peer.replyInfo(attached: true, leds: 2)
        try peer.neutralize(serial)
        try check(serial.snapshot.generation == generation && serial.snapshot.leds?.capsLock == true,
                  "target recovery reopened port or lost LEDs")
        var refusal: TextTypingResult?
        serial.startTypingASCII("A", onProgress: { _ in }, onComplete: { refusal = $0 })
        try peer.typingPreflight(leds: 2)
        try peer.releases()
        try wait("Caps Lock refusal") { refusal != nil }
        guard case .failed(let progress, let reason) = refusal,
              progress.confirmedCount == 0, reason.contains("Caps Lock") else {
            throw Failure("accepted alphabetic input with target Caps Lock on")
        }
        try peer.expectQuiet(for: 0.035)
        print("PASS Target USB detach and auto-recovery on same port, Caps Lock refusal")
    }

    private static func backpressure() throws {
        let serial = KVMSerial()
        let peer = try Peer(serial, keepSlave: true)
        defer { peer.unplug() }
        try peer.handshake(serial)
        // Let the 10 ms inter-frame interval expire first. Otherwise the two events
        // could merge in the pacing queue without the driver ever hitting EAGAIN.
        try peer.expectQuiet(for: 0.020)
        let count = try peer.fillUntilBlocked()
        serial.mouse(.zero, buttons: 0, motion: true)
        try wait("blocked write queued") { serial.snapshot.queuedFrames == 1 }
        serial.mouse(CGPoint(x: 1, y: 0), buttons: 0, motion: true)
        try check(serial.snapshot.queuedFrames == 1, "blocked motion was not replaced")
        try peer.drainPadding(count)
        try peer.expect(mouse(x: 4095, y: 0))
        try peer.send(mouseACK)
        try wait("writer recovered") { serial.ready && serial.snapshot.queuedFrames == 0 }
        print("PASS EAGAIN after \(count) bytes, resumed with newest motion")
    }

    private static func switchPorts() throws {
        let serial = KVMSerial()
        let first = try Peer(serial)
        defer { first.unplug() }
        try first.handshake(serial)
        let generation = serial.snapshot.generation
        serial.keyboard(1, [4])
        try first.expect(keyboard(1, 4))
        try first.send(keyACK)
        let next = try Peer(serial, keepSlave: true)
        defer { next.unplug() }
        try first.expect(keyboard())
        try first.send(keyACK)
        try first.expect(mouse())
        try check(serial.snapshot.phase == .closing && serial.snapshot.generation == generation,
                  "switched before old releases were acknowledged")
        try first.send(mouseACK)
        try next.handshake(serial)
        try check(serial.snapshot.generation > generation, "new port was not installed")
        serial.sendSpecialCombo(.ctrlAltDelete)
        for report in [keyboard(5), keyboard(5, 76), keyboard(5), keyboard()] {
            try next.expect(report)
            try next.send(keyACK)
        }
        try wait("special key release") { serial.snapshot.queuedFrames == 0 }
        print("PASS release before port switch, Ctrl + Alt + Del followed by neutral report")
    }

    private static func samePathReconnect() throws {
        let serial = KVMSerial()
        let peer = try Peer(serial)
        defer { peer.unplug() }
        try peer.handshake(serial)
        serial.mouse(CGPoint(x: 0.25, y: 0.75), buttons: 1)
        try peer.expect(mouse(1, x: 1024, y: 3071))
        try peer.send(mouseACK)
        serial.openPort(peer.path)
        try peer.releases(x: 1024, y: 3071)
        try peer.handshake(serial, x: 1024, y: 3071)
        let other = try Peer(serial, keepSlave: true)
        defer { other.unplug() }
        try peer.releases(x: 1024, y: 3071)
        try other.handshake(serial)
        print("PASS same-path pointer retention and center on a different port")
    }

    private static func reconnect() throws {
        let serial = KVMSerial()
        let original = try Peer(serial)
        try original.handshake(serial)
        let generation = serial.snapshot.generation
        serial.keyboard(0, [4])
        serial.keyboard(0, [5])
        try original.expect(keyboard(0, 4))
        original.unplug()
        try wait("serial disconnect") { !serial.connected }
        try check(!serial.error.isEmpty, "silent disconnect")
        let replacement = try Peer(serial)
        defer { replacement.unplug() }
        try replacement.handshake(serial)
        try check(serial.snapshot.generation > generation, "stale port generation")
        serial.keyboard(0, [6])
        try replacement.expect(keyboard(0, 6))
        try replacement.send(keyACK)
        try wait("new port ACK") { serial.snapshot.queuedFrames == 0 }
        print("PASS PTY disconnect and reconnect, no stale input")
    }

    private static func typing() throws {
        let serial = KVMSerial()
        let peer = try Peer(serial)
        defer { peer.unplug() }
        try peer.handshake(serial)
        var result: TextTypingResult?
        var progress: TextTypingProgress?
        serial.startTypingASCII("aB", onProgress: { progress = $0 }, onComplete: { result = $0 })
        try peer.typingPreflight()
        try peer.expect(keyboard(0, 4))
        try peer.send(keyACK)
        try peer.expect(keyboard())
        try check(progress?.confirmedCount == 0, "confirmed before key-up ACK")
        try peer.send(keyACK)
        try peer.expect(frame(1, []))
        try peer.replyInfo(attached: true)
        try peer.expect(keyboard(2))
        try peer.send(keyACK)
        try peer.expect(keyboard(2, 5))
        serial.cancelTyping()
        try wait("text cancellation") { result != nil }
        let partial = TextTypingProgress(confirmedCount: 1, totalCount: 2, uncertainInFlight: true)
        try check(result == .cancelled(partial), "incorrect confirmed/uncertain count \(String(describing: result))")
        // Restart before the old press ACK. Its late ACK must not advance
        // the new text or bypass either the release barrier or the LED check.
        result = nil
        serial.startTypingASCII("a", onProgress: { _ in }, onComplete: { result = $0 })
        try peer.send(keyACK)
        try peer.releases()
        try peer.typingPreflight()
        for packet in [keyboard(0, 4), keyboard()] {
            try peer.expect(packet)
            try peer.send(packet[3] == 2 ? keyACK : mouseACK)
        }
        try peer.expect(frame(1, []))
        try peer.replyInfo(attached: true)
        try wait("typing resumed") { result != nil }
        try check(result == .completed(TextTypingProgress(confirmedCount: 1, totalCount: 1, uncertainInFlight: false)),
                  "failed to resume typing after cancellation")
        print("PASS typing confirms on key-up only, cancellation releases pending key, clean restart")
    }

    private static func typingMultiline() throws {
        let serial = KVMSerial()
        let peer = try Peer(serial)
        defer { peer.unplug() }
        try peer.handshake(serial)
        var result: TextTypingResult?
        serial.startTypingASCII("a\r\n\t1", allowMultiline: true, onProgress: { _ in }, onComplete: { result = $0 })
        try peer.typingPreflight()
        for usage: UInt8 in [4, 40, 43, 30] { // a, Enter (collapsed CRLF), Tab, 1
            try peer.expect(keyboard(0, usage))
            try peer.send(keyACK)
            try peer.expect(keyboard())
            try peer.send(keyACK)
        }
        try peer.expect(frame(1, []))
        try peer.replyInfo(attached: true)
        try wait("multiline typing completed") { result != nil }
        try check(result == .completed(TextTypingProgress(confirmedCount: 4, totalCount: 4, uncertainInFlight: false)),
                  "multiline typing result \(String(describing: result))")
        print("PASS multiline ASCII typing (CRLF -> single Enter, Tab -> HID 43)")
    }

    private static func typingInterlocks() throws {
        let serial = KVMSerial()
        let peer = try Peer(serial)
        defer { peer.unplug() }
        try peer.handshake(serial, leds: 2)
        var result: TextTypingResult?
        serial.startTypingASCII("a2B", onProgress: { _ in }, onComplete: { result = $0 })
        // The old LED sample is on. The fresh GET_INFO turns it off.
        try peer.typingPreflight()
        try peer.expect(keyboard(0, 4))
        try peer.expectQuiet(for: 0.260)
        try peer.send(keyACK)
        try peer.expect(keyboard())
        // Cross a probe interval without putting either ACK near its own deadline.
        try peer.expectQuiet(for: 0.260)
        try peer.send(keyACK)
        try peer.expect(frame(1, []))
        try peer.replyInfo(attached: true, leds: 2)
        try peer.releases()
        try wait("Caps Lock interrupted typing") { result != nil && serial.snapshot.queuedFrames == 0 }
        guard case .failed(let progress, let reason) = result,
              progress == TextTypingProgress(confirmedCount: 1, totalCount: 3, uncertainInFlight: false),
              reason.contains("Caps Lock") else { throw Failure("wrong Caps Lock result \(String(describing: result))") }
        result = nil
        serial.startTypingASCII("1", onProgress: { _ in }, onComplete: { result = $0 })
        try peer.typingPreflight(leds: 2)
        try peer.expect(keyboard(0, 30))
        try peer.send(keyACK)
        try peer.expect(keyboard())
        try peer.send(keyACK)
        try peer.expect(frame(1, []))
        try peer.replyInfo(attached: true, leds: 2)
        try wait("numeric input with Caps Lock") { result != nil }
        guard case .completed = result else { throw Failure("Caps Lock blocked digits") }
        // Fast-ACK "ab" with Caps Lock toggled between 'a' and 'b' (no 260ms sleep), plus merged [off, on] GET_INFO burst.
        result = nil
        serial.startTypingASCII("ab", onProgress: { _ in }, onComplete: { result = $0 })
        try peer.typingPreflight(leds: 0)
        try peer.expect(keyboard(0, 4))
        try peer.send(keyACK)
        try peer.expect(keyboard())
        try peer.send(keyACK)
        try peer.expect(frame(1, []))
        try peer.send(frame(0x81, [0x30, 1, 0, 0, 0, 0, 0, 0]) +
                      frame(0x81, [0x30, 1, 2, 0, 0, 0, 0, 0]))
        try peer.releases()
        try wait("fast-ACK Caps Lock interrupted typing") { result != nil && serial.snapshot.queuedFrames == 0 }
        guard case .failed(let fastProgress, let fastReason) = result,
              fastProgress == TextTypingProgress(confirmedCount: 1, totalCount: 2, uncertainInFlight: false),
              fastReason.contains("Caps Lock") else {
            throw Failure("wrong fast-ACK Caps Lock result \(String(describing: result))")
        }
        print("PASS fresh GET_INFO, fast-ACK & merged-burst Caps Lock abort, numeric suffix allowed")
    }

    private static func typingNegativeReply() throws {
        let serial = KVMSerial()
        let peer = try Peer(serial, keepSlave: true)
        defer { peer.unplug() }
        try peer.handshake(serial)
        var result: TextTypingResult?
        serial.startTypingASCII("a", onProgress: { _ in }, onComplete: { result = $0 })
        try peer.typingPreflight()
        try peer.expect(keyboard(0, 4))
        try peer.send(keyACK)
        try peer.expect(keyboard())
        try peer.send(keyACK)
        try peer.expect(frame(1, []))
        try check(result == nil, "reported success before checking the final response")
        try peer.send(frame(0xC2, [0xE6]))
        try wait("late typing rejection") { !serial.connected && result != nil }
        guard case .failed(_, let reason) = result, reason.contains("230") else {
            throw Failure("late C2/E6 falsely completed text")
        }
        print("PASS late C2/E6 after repeated key ACK fails the typing operation")
    }

    @MainActor
    private static func exitTimeout() throws {
        let requests = TransferCloseRequests()
        var replies: [TerminationAttempt.Outcome] = []
        var withdrawals = 0
        let blocked = TerminationAttempt { replies.append($0) }
        blocked.withdraw = requests.add(timeout: nil, onDecision: { allow in
            if blocked.transferResolved(allow) { blocked.serialClosed() }
        }) { withdrawals += 1 }
        try check(replies.isEmpty, "timeout before user choice")
        blocked.waitForIO(seconds: 0.01)
        blocked.waitForIO(seconds: 5)
        try wait("bounded termination") { !replies.isEmpty }
        try check(replies == [.timedOut] && withdrawals == 1 && requests.isEmpty, "timeout did not withdraw close")
        requests.resolve(true)
        blocked.serialClosed()
        try check(!blocked.transferResolved(true) && replies == [.timedOut], "late successful exit after timeout")
        let retry = TerminationAttempt { replies.append($0) }
        retry.withdraw = requests.add(timeout: nil, onDecision: { allow in
            if retry.transferResolved(allow) { retry.serialClosed() }
        }) { withdrawals += 1 }
        retry.waitForIO(seconds: 0)
        requests.resolve(true)
        retry.serialClosed()
        let declined = TerminationAttempt { replies.append($0) }
        try check(!declined.transferResolved(false) && !declined.transferResolved(true), "decline later accepted")
        let readingResult = TerminationAttempt { replies.append($0) }
        var progressVisible = true
        readingResult.transferInProgress = { progressVisible }
        readingResult.withdraw = { withdrawals += 1 }
        readingResult.waitForIO(seconds: 0)
        progressVisible = false
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.015))
        try check(replies == [.timedOut, .terminated, .cancelled] && withdrawals == 1,
                  "repeated reply or false I/O timeout while reading the completion alert")
        try check(readingResult.transferResolved(true), "finished transfer lost its confirmation")
        print("PASS bounded USB exit, withdrawal, late results, retry and exactly one reply per attempt")
    }

    private static func transfers() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("NanoKVM-Integration-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try checkTransfers(in: base)
        } catch {
            try fm.removeItem(at: base)
            throw error
        }
        try fm.removeItem(at: base)
        print("PASS USBBatch direct UTF-8, symlink rejection, cancellation and mount replacement")
    }

    private static func checkTransfers(in base: URL) throws {
        let fm = FileManager.default
        let disk = base.appendingPathComponent("disk", isDirectory: true)
        let original = base.appendingPathComponent("removed", isDirectory: true)
        try fm.createDirectory(at: disk, withIntermediateDirectories: false)
        let text = "  Test 中文\r\nA\nB\rC\t \u{301}"
        let name = "剪贴板.txt"
        let payload = ClipboardPayload.encode(text, mode: .exactUTF8)
        let batch = try USBBatch.copy([.clipboard(filename: name, data: payload)], to: disk, device: -1, validate: {})
        try check(try Data(contentsOf: batch.appendingPathComponent(name)) == Data(text.utf8), "changed UTF-8")
        try check(try fm.contentsOfDirectory(atPath: base.path) == ["disk"], "extra clipboard file")
        let link = base.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: batch.appendingPathComponent(name))
        do {
            _ = try USBBatch.copy([link], to: disk, device: -1, validate: {})
            throw Failure("followed symlink")
        } catch let error as TransferProblem {
            try check(error.message.contains("符号链接"), error.message)
        }
        let large = BatchSource.clipboard(filename: name, data: Data(repeating: 0x41, count: 2 * 1024 * 1024 + 1))
        let token = TransferCancellation()
        do {
            _ = try USBBatch.copy([large], to: disk, device: -1, validate: {}, cancellation: token) { value in
                if value.completedBytes > 0 && value.completedBytes < value.totalBytes { token.cancel() }
            }
            throw Failure("published cancelled copy")
        } catch let error as TransferProblem {
            try check(error == .cancelled, error.message)
        }
        try check(try fm.contentsOfDirectory(atPath: disk.path) == [batch.lastPathComponent], "unremoved temporary files")

        // Replace the directory at the same path and on the same filesystem during a write.
        // No error is injected: USBBatch has to detect the changed mount identity itself.
        let replacementFile = disk.appendingPathComponent(name)
        let marker = Data([0xCF, 0x01])
        let volume = USBVolume(root: disk, name: "disk", uuid: nil, device: -1)
        var midFile = false, swapped = false, ejected = false
        do {
            _ = try USBBatch.transfer([large], to: volume, validate: {
                guard midFile && !swapped else { return }
                try fm.moveItem(at: disk, to: original)
                try fm.createDirectory(at: disk, withIntermediateDirectories: false)
                try marker.write(to: replacementFile)
                swapped = true
            }, eject: { _ in ejected = true }, onProgress: { value in
                midFile = value.completedBytes > 0 && value.completedBytes < value.totalBytes
            })
            throw Failure("published across a mount replacement")
        } catch let error as TransferProblem {
            try check(error.message.contains(TransferProblem.disconnected.message), error.message)
        }
        try check(swapped && !ejected && midFile, "did not halt mid-file or ejected replacement")
        try check(try fm.contentsOfDirectory(atPath: disk.path) == [name] && Data(contentsOf: replacementFile) == marker,
                  "replacement was modified")
        let entries = try fm.contentsOfDirectory(atPath: original.path)
        try check(entries.count == 2 && entries.contains(batch.lastPathComponent) && entries.contains { $0.hasSuffix(".partial") },
                  "unexpected publication or deletion on removed volume")
    }
}
