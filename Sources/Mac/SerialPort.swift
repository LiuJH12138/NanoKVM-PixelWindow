import Foundation
import Darwin
import IOKit
import IOKit.serial

struct SerialDiscovery {
    let available: () -> [String]
    let observe: (DispatchQueue, @escaping () -> Void) -> (() -> Void)?

    static let ch340 = SerialDiscovery(available: CH340Monitor.available) { queue, changed in
        guard let monitor = CH340Monitor(queue: queue, changed: changed) else { return nil }
        return { monitor.stop() }
    }
}

struct SerialSnapshot: Equatable {
    let generation: UInt64
    let phase: SerialPhase
    let targetAttached: Bool
    let leds: KeyboardLEDs?
    let queuedFrames: Int
    let error: String
    let selectedPath: String?
    let activePath: String?
    let autoConnectEnabled: Bool
    let lastInputWarning: String?
    let lastReleaseConfirmed: Bool?
    var connected: Bool { phase.connected }
    var ready: Bool { phase == .ready }
}

/// TextTyper validates printable ASCII. A single pass at start is enough to
/// decide whether any unsent letter remains, even for long clipboard strings.
struct TypingLEDPolicy {
    private let lastLetter: Int

    init(_ text: String) {
        let bytes = text.utf8
        let index = bytes.lastIndex { (65...90).contains($0) || (97...122).contains($0) }
        lastLetter = index.map { bytes.distance(from: bytes.startIndex, to: $0) + 1 } ?? 0
    }

    init(lastLetterPosition: Int) {
        lastLetter = lastLetterPosition
    }

    func blocked(by leds: KeyboardLEDs, progress: TextTypingProgress) -> Bool {
        let sent = progress.confirmedCount + (progress.uncertainInFlight ? 1 : 0)
        return leds.capsLock && sent < lastLetter
    }
}

/// Clients may read snapshots from any thread. No callbacks are made while
/// executing a synchronous client request on the serial queue.
final class KVMSerial {
    private let driver: SerialDriver

    init(discovery: SerialDiscovery = .ch340) { driver = SerialDriver(discovery: discovery) }

    deinit {
        driver.queue.async { [driver] in
            driver.stopMonitor()
            driver.releaseAndClose(timeout: 0.35, completion: { _ in })
        }
    }

    var snapshot: SerialSnapshot { driver.queue.sync { driver.snapshot } }
    var lastPointer: AbsoluteMouseReport { driver.queue.sync { driver.lastPointer } }
    var connected: Bool { snapshot.connected }
    var ready: Bool { snapshot.ready }
    var selectedPath: String? { snapshot.selectedPath }
    var error: String { snapshot.error }
    var onSnapshot: ((SerialSnapshot) -> Void)? {
        get { driver.queue.sync { driver.onSnapshot } }
        set { driver.queue.sync { driver.onSnapshot = newValue } }
    }

    func available() -> [String] { driver.discovery.available() }

    func startHotplugMonitor() {
        driver.queue.async { [driver] in driver.startMonitor() }
    }

    func setVideoLive(_ live: Bool) { driver.setVideoLive(live) }

    func setAutoConnectEnabled(_ enabled: Bool) {
        driver.queue.async { [driver] in driver.setAutoConnectEnabled(enabled) }
    }

    func clearInputWarning() {
        driver.queue.async { [driver] in driver.clearInputWarning() }
    }

    func stopHotplugMonitor() {
        driver.queue.async { [driver] in driver.stopMonitor() }
    }

    func connect(path: String? = nil) {
        driver.queue.async { [driver] in driver.connect(path: path) }
    }

    func select(_ path: String) {
        driver.queue.async { [driver] in driver.reconnect(selecting: path) }
    }

    func reconnect() {
        driver.queue.async { [driver] in driver.reconnect() }
    }

    /// A direct path is useful for an openpty peer. It is never saved or
    /// used for automatic retries. The app uses only the selected CH340.
    func openPort(_ path: String) {
        driver.queue.sync { driver.openDirect(path) }
    }

    func releaseAndClose(timeout: TimeInterval = 0.35, completion: @escaping () -> Void) {
        releaseAndClose(timeout: timeout) { _ in completion() }
    }

    func releaseAndClose(timeout: TimeInterval = 0.35, completion: @escaping (Bool) -> Void) {
        driver.queue.async { [driver] in driver.releaseAndClose(timeout: timeout, completion: completion) }
    }

    func keyboard(_ modifiers: UInt8, _ keys: [UInt8]) {
        let report = KeyboardReport(modifiers: modifiers, keys: keys)
        driver.queue.async { [driver] in driver.send(.keyboard(report)) }
    }

    func mouse(_ point: CGPoint, buttons: UInt8, wheel: Int = 0, motion: Bool = false) {
        func coordinate(_ value: CGFloat) -> UInt16 {
            UInt16((max(0, min(1, value)) * 4095).rounded())
        }
        guard point.x.isFinite, point.y.isFinite else { return }
        let x = coordinate(point.x), y = coordinate(point.y)
        driver.queue.async { [driver] in
            if wheel == 0 {
                let report = AbsoluteMouseReport(x: x, y: y, buttons: buttons)
                driver.send(motion ? .mouseMotion(report) : .mouseButton(report))
            } else {
                var rest = max(-508, min(508, wheel))
                while rest != 0 && driver.acceptsInput {
                    let report = AbsoluteMouseReport(x: x, y: y, buttons: buttons, wheel: rest)
                    driver.send(.wheel(report))
                    rest -= Int(report.wheel)
                }
            }
        }
    }

    func sendMouseReport(_ report: AbsoluteMouseReport, motion: Bool = false) {
        driver.queue.async { [driver] in
            if report.wheel != 0 {
                driver.send(.wheel(report))
            } else {
                driver.send(motion ? .mouseMotion(report) : .mouseButton(report))
            }
        }
    }

    func resetInput() {
        driver.queue.async { [driver] in driver.resetInput() }
    }

    func sendSpecialCombo(_ combo: SpecialKeyCombo) {
        sendKeyReports(combo.reports)
    }

    func sendKeyReports(_ reports: [KeyboardReport]) {
        driver.queue.async { [driver] in
            for report in reports { driver.send(.keyboard(report)) }
        }
    }

    func startTypingASCII(_ text: String, allowMultiline: Bool = false,
                          ledCheckInterval: Int = 1, coalesceShift: Bool = false,
                          mode: TextTypingMode = .ascii,
                          onProgress: @escaping (TextTypingProgress) -> Void,
                          onComplete: @escaping (TextTypingResult) -> Void) {
        driver.queue.async { [driver] in
            driver.startTyping(text, allowMultiline: allowMultiline,
                               ledCheckInterval: ledCheckInterval, coalesceShift: coalesceShift,
                               mode: mode, onProgress: onProgress, onComplete: onComplete)
        }
    }

    func cancelTyping() {
        driver.queue.async { [driver] in
            if driver.isTyping { driver.resetInput() }
        }
    }
}

/// All sources that ever observed this descriptor, including transient write
/// sources, join this group. Only its final notification can recycle the fd.
private final class SerialDescriptor {
    let fd: Int32
    let reader: DispatchSourceRead
    let timer: DispatchSourceTimer
    var writer: DispatchSourceWrite?
    private let saved: termios
    private let cancellations = DispatchGroup()

    init(fd: Int32, saved: termios, queue: DispatchQueue) {
        self.fd = fd
        self.saved = saved
        reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        timer = DispatchSource.makeTimerSource(queue: queue)
    }

    func activate(_ source: DispatchSourceProtocol) {
        cancellations.enter()
        source.setCancelHandler { [cancellations] in cancellations.leave() }
        source.activate()
    }

    func close(on queue: DispatchQueue, completion: @escaping () -> Void) {
        reader.cancel()
        writer?.cancel()
        timer.cancel()
        cancellations.notify(queue: queue) { [saved, fd] in
            var original = saved
            tcsetattr(fd, TCSANOW, &original)
            Darwin.close(fd)
            completion()
        }
    }
}

private final class SerialDriver {
    let queue = DispatchQueue(label: "local.nanokvm.serial", qos: .userInteractive)
    // The controller supplies the path from the confirmed *video* binding.
    // Never silently follow a legacy global default or a different instance.
    private var selectedPath: String?
    private var lastOpenedPath: String?
    private let videoLock = NSLock()
    private var live = false
    private var videoEpoch: UInt64 = 0
    private var videoLive: Bool { videoLock.withLock { live } }
    private var generation: UInt64 = 0
    private var machine = SerialMachine()
    private var port: SerialDescriptor?
    private var retiring = false
    private var completions: [(Bool) -> Void] = []
    let discovery: SerialDiscovery
    private var stopObserving: (() -> Void)?
    private var retry: DispatchWorkItem?
    private var retryIndex = 0
    private var autoConnectEnabled = false
    private var selectedPresent = false
    private enum OpenRequest { case selected, direct(String) }
    private var pendingOpen: OpenRequest?

    private enum TypingStage {
        case release, requestLEDs, interCharLEDs, checkingLEDs
        case enableNumLockDown, enableNumLockUp, verifyNumLock
        case typing
        case restoreNumLockDown, restoreNumLockUp, finishing
    }
    private var typer: TextTyper?
    private var typingStage = TypingStage.release
    private var typingLEDs: TypingLEDPolicy?
    private var typingLEDCheckInterval = 1
    private var typingCharsSinceLEDCheck = 0
    private var typingRestoringNumLock = false
    private var typingNumLockSequence: UInt64?
    private var progressHandler: ((TextTypingProgress) -> Void)?
    private var completionHandler: ((TextTypingResult) -> Void)?
    var isTyping: Bool { typer != nil }
    var lastPointer: AbsoluteMouseReport { machine.lastWrittenPointer }
    var acceptsInput: Bool { videoLive && !isTyping && machine.phase == .ready }
    var onSnapshot: ((SerialSnapshot) -> Void)?

    private var now: UInt64 { DispatchTime.now().uptimeNanoseconds }

    init(discovery: SerialDiscovery) { self.discovery = discovery }

    var snapshot: SerialSnapshot {
        let value = machine.snapshot
        return SerialSnapshot(generation: generation, phase: value.phase, targetAttached: value.targetAttached,
                              leds: value.leds, queuedFrames: value.queuedFrames, error: value.error,
                              selectedPath: selectedPath, activePath: value.connected ? lastOpenedPath : nil,
                              autoConnectEnabled: autoConnectEnabled && videoLive,
                              lastInputWarning: value.lastInputWarning, lastReleaseConfirmed: value.lastReleaseConfirmed)
    }

    /// Revocation is synchronous with capture, including a final check at the
    /// nonblocking write. Re-enabling must wait behind the old session's cleanup.
    func setVideoLive(_ value: Bool) {
        videoLock.withLock {
            videoEpoch &+= 1
            let epoch = videoEpoch
            if !value {
                live = false
                queue.async { [self] in videoLost() }
            } else {
                queue.async { [self] in
                    videoLock.withLock { if videoEpoch == epoch { live = true } }
                }
            }
        }
    }

    private func videoLost() {
        setAutoConnectEnabled(false)
        pendingOpen = nil
        if let progress = typer?.progress { completeText(.failed(progress, "画面已离线，已停止逐字键入。")) }
        if port != nil && machine.phase != .closing { apply(machine.beginGracefulClose(now: now)) }
    }

    func setAutoConnectEnabled(_ enabled: Bool) {
        autoConnectEnabled = enabled && videoLive
        if !autoConnectEnabled {
            cancelRetry()
            if case .selected = pendingOpen { pendingOpen = nil }
        }
    }

    func clearInputWarning() { apply(machine.clearInputWarning()) }

    func startMonitor() {
        guard stopObserving == nil else { return }
        stopObserving = discovery.observe(queue) { [weak self] in self?.devicesChanged() }
        devicesChanged()
    }

    func stopMonitor() {
        setAutoConnectEnabled(false)
        stopObserving?()
        stopObserving = nil
    }

    private func devicesChanged() {
        guard autoConnectEnabled, videoLive, let path = selectedPath else { return }
        let wasPresent = selectedPresent
        selectedPresent = discovery.available().contains(path)
        if !selectedPresent {
            cancelRetry()
            if wasPresent && port != nil && machine.phase != .closing {
                apply(machine.fail("键鼠串口已拔出，输入可能未完成。"))
            }
        } else if !wasPresent {
            retryIndex = 0
            scheduleRetry()
        }
    }

    private func cancelRetry() {
        retry?.cancel()
        retry = nil
    }

    private func scheduleRetry() {
        guard autoConnectEnabled, videoLive, stopObserving != nil, selectedPresent, retry == nil, port == nil, !retiring,
              pendingOpen == nil, let path = selectedPath else { return }
        let delays = [500, 1_000, 2_000, 4_000, 8_000]
        let delay = delays[retryIndex]
        retryIndex = min(retryIndex + 1, delays.count - 1)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retry = nil
            guard self.autoConnectEnabled, self.videoLive, self.selectedPath == path,
                  self.port == nil, !self.retiring else { return }
            self.open(.selected)
        }
        retry = work
        queue.asyncAfter(deadline: .now() + .milliseconds(delay), execute: work)
    }

    func connect(path: String?) {
        guard port == nil || machine.phase == .closing || path != lastOpenedPath else { return }
        reconnect(selecting: path)
    }

    func reconnect(selecting path: String? = nil) {
        guard autoConnectEnabled, videoLive else { return }
        if let path { selectedPath = path }
        requestOpen(.selected)
    }

    func openDirect(_ path: String) { requestOpen(.direct(path)) }

    private func requestOpen(_ request: OpenRequest) {
        guard videoLive else { return }
        cancelRetry()
        if case .direct = request { autoConnectEnabled = false }
        retryIndex = 0
        if port != nil || retiring {
            pendingOpen = request
            cancelText()
            if !retiring { apply(machine.beginGracefulClose(now: now)) }
        } else {
            open(request)
        }
    }

    private func open(_ request: OpenRequest) {
        guard videoLive else { return }
        if case .selected = request, !autoConnectEnabled { return }
        generation &+= 1
        apply(machine.beginConnecting())
        let path: String
        switch request {
        case .selected:
            selectedPresent = selectedPath.map { discovery.available().contains($0) } ?? false
            guard let selectedPath, selectedPresent else {
                apply(machine.fail("请从「控制」菜单选择 NanoKVM 的 USB 串口。"))
                return
            }
            path = selectedPath
        case .direct(let directPath):
            path = directPath
        }
        let fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == EBUSY || errno == EACCES || errno == EPERM {
                autoConnectEnabled = false
                apply(machine.fail("串口被占用或拒绝访问。请关闭其他控制窗口后手动重连。"))
            } else {
                apply(machine.fail("无法打开 NanoKVM 串口。"))
            }
            return
        }
        guard ioctl(fd, TIOCEXCL) == 0 else {
            autoConnectEnabled = false
            Darwin.close(fd)
            apply(machine.fail("无法独占串口。请关闭其他控制窗口后手动重连。"))
            return
        }
        var saved = termios()
        guard tcgetattr(fd, &saved) == 0 else {
            Darwin.close(fd)
            apply(machine.fail("无法读取串口配置。"))
            return
        }
        var config = saved
        cfmakeraw(&config)
        config.c_cflag &= ~tcflag_t(CSTOPB | PARENB | CRTSCTS)
        config.c_cflag |= tcflag_t(CLOCAL | CREAD | CS8)
        guard cfsetspeed(&config, speed_t(B57600)) == 0,
              tcsetattr(fd, TCSANOW, &config) == 0, tcflush(fd, TCIOFLUSH) == 0 else {
            tcsetattr(fd, TCSANOW, &saved)
            Darwin.close(fd)
            apply(machine.fail("无法配置 NanoKVM 串口。"))
            return
        }
        let descriptor = SerialDescriptor(fd: fd, saved: saved, queue: queue)
        port = descriptor
        descriptor.reader.setEventHandler { [weak self, weak descriptor] in
            guard let self, let descriptor, self.port === descriptor else { return }
            self.readReady(descriptor)
        }
        // Keep the driver alive through a graceful close even after the owner
        // disappears. Cancelling this source breaks the connection lifetime.
        descriptor.timer.setEventHandler { [self, weak descriptor] in
            guard let descriptor, port === descriptor else { return }
            apply(machine.timerFired(now: now))
        }
        descriptor.activate(descriptor.reader)
        descriptor.activate(descriptor.timer)
        let samePort = lastOpenedPath == path
        lastOpenedPath = path
        apply(machine.didOpen(now: now, samePort: samePort))
    }

    func releaseAndClose(timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        setAutoConnectEnabled(false)
        pendingOpen = nil
        completions.append(completion)
        cancelText()
        guard !retiring else { return }
        let seconds = timeout.isFinite ? min(0.35, max(0, timeout)) : 0.35
        apply(machine.beginGracefulClose(now: now, timeoutNs: UInt64(seconds * 1_000_000_000)))
    }

    private func closeDescriptor() {
        guard let descriptor = port else {
            if !retiring { finishedClosing() }
            return
        }
        port = nil
        retiring = true
        descriptor.close(on: queue) { [self] in
            retiring = false
            finishedClosing()
        }
    }

    private func finishedClosing() {
        let callbacks = completions
        completions.removeAll()
        let confirmed = machine.phase == .disconnected && machine.lastReleaseConfirmed == true
        if !callbacks.isEmpty { DispatchQueue.main.async { callbacks.forEach { $0(confirmed) } } }
        if let request = pendingOpen {
            pendingOpen = nil
            open(request)
        } else {
            scheduleRetry()
        }
    }

    private func apply(_ actions: [SerialAction]) {
        for action in actions {
            switch action {
            case .notifySnapshot(let state):
                if state.ready || state.phase == .waitingForTarget { retryIndex = 0 }
                if !state.ready, let progress = typer?.progress {
                    completeText(.failed(progress, state.error.isEmpty ? "键鼠连接已中断。" : state.error))
                }
                if state.ready && machine.phase == .ready && typingStage == .typing && stopForCapsLock() { return }
                if let onSnapshot {
                    let value = snapshot
                    DispatchQueue.main.async { onSnapshot(value) }
                }
            case .scheduleTimer(let deadline):
                port?.timer.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline), repeating: .never)
            case .write(let bytes):
                write(bytes)
            case .closePort:
                closeDescriptor()
            case .didFinishGracefulClose:
                // Client completions wait for descriptor cancellation as well.
                break
            case .didAcknowledgeKeyboard(let sequence):
                if typingNumLockSequence == sequence {
                    typingNumLockSequence = nil
                    switch typingStage {
                    case .enableNumLockDown: typingStage = .enableNumLockUp
                    case .enableNumLockUp: typingStage = .verifyNumLock
                    case .restoreNumLockDown: typingStage = .restoreNumLockUp
                    case .restoreNumLockUp: typingStage = .typing
                    default: break
                    }
                    break
                }
                let before = typer?.progress.confirmedCount ?? 0
                if typer?.acknowledge(sequence: sequence) == true, let typer {
                    report(typer.progress)
                    if typer.progress.confirmedCount > before, !typer.isFinished,
                       typingLEDs?.blocked(by: KeyboardLEDs(raw: 2), progress: typer.progress) == true {
                        typingCharsSinceLEDCheck += 1
                        let shouldProbe: Bool
                        if typingLEDCheckInterval <= 1 {
                            shouldProbe = true
                        } else {
                            // Batch LED probes in fast typing mode and skip probes when the next char is not a letter
                            // or while Shift is coalesced across consecutive shifted characters (probes require neutral keyboard).
                            shouldProbe = !typer.holdingShift &&
                                typingCharsSinceLEDCheck >= typingLEDCheckInterval &&
                                typer.nextCharacterIsLetter
                        }
                        if shouldProbe {
                            typingCharsSinceLEDCheck = 0
                            // Reuse an in-flight periodic probe or request a fresh one before the next letter.
                            typingStage = machine.snapshot.queuedFrames > 0 ? .checkingLEDs : .interCharLEDs
                        }
                    }
                }
            }
        }
        if machine.phase == .ready && machine.snapshot.queuedFrames == 0 && isTyping { pullText() }
    }

    private func readReady(_ descriptor: SerialDescriptor) {
        var buffer = [UInt8](repeating: 0, count: 1024)
        var actions: [SerialAction] = []
        // Drain the whole old transaction before starting the next write.
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor.fd, $0.baseAddress!, $0.count) }
            if count > 0 {
                actions += machine.receive(buffer.prefix(count), now: now)
                if !machine.phase.connected { break }
            } else if count < 0 && errno == EINTR {
                continue
            } else if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                break
            } else {
                let message = count == 0 ? "键鼠串口已断开。" :
                    (errno == EIO ? "键鼠串口发生 I/O 错误。" : "读取键鼠串口失败。")
                // Account for a final complete ACK without issuing another write.
                apply(actions.filter { if case .didAcknowledgeKeyboard = $0 { return true }; return false }
                      + machine.fail(message + "输入可能未完成。"))
                return
            }
        }
        apply(actions)
    }

    private func write(_ bytes: [UInt8]) {
        guard let descriptor = port, machine.phase.connected else { return }
        let result: (Int, Int32)? = videoLock.withLock {
            guard live || machine.mayWriteWhileOffline else { return nil }
            let count = bytes.withUnsafeBytes { Darwin.write(descriptor.fd, $0.baseAddress!, $0.count) }
            return (count, errno)
        }
        guard let (count, writeError) = result else { videoLost(); return }
        if count > 0 {
            if let sequence = machine.writingKeyboardSequence {
                typer?.didStartWriting(sequence: sequence)
            }
            apply(machine.didWrite(count: count, now: now))
        } else if count < 0 && (writeError == EAGAIN || writeError == EWOULDBLOCK || writeError == EINTR) {
            apply(machine.didWrite(count: 0, now: now))
            guard port === descriptor, descriptor.writer == nil else { return }
            let source = DispatchSource.makeWriteSource(fileDescriptor: descriptor.fd, queue: queue)
            descriptor.writer = source
            source.setEventHandler { [weak self, weak descriptor] in
                guard let self, let descriptor, self.port === descriptor else { return }
                descriptor.writer?.cancel()
                descriptor.writer = nil
                self.apply(self.machine.writable(now: self.now))
            }
            descriptor.activate(source)
        } else {
            apply(machine.fail("写入键鼠串口失败，输入可能未完成。"))
        }
    }

    func send(_ frame: SerialFrame) {
        guard acceptsInput else { return }
        apply(machine.enqueue(frame, now: now))
    }

    func resetInput() {
        cancelText()
        apply(machine.resetInput(now: now))
    }

    func startTyping(_ text: String, allowMultiline: Bool = false,
                     ledCheckInterval: Int = 1, coalesceShift: Bool = false,
                     mode: TextTypingMode = .ascii,
                     onProgress: @escaping (TextTypingProgress) -> Void,
                     onComplete: @escaping (TextTypingResult) -> Void) {
        let fallbackProgress = TextTypingProgress(confirmedCount: 0, totalCount: text.count, uncertainInFlight: false)
        guard acceptsInput else {
            let reason = isTyping ? "已有文本正在键入。" : "键鼠尚未就绪。"
            DispatchQueue.main.async { onComplete(.failed(fallbackProgress, reason)) }
            return
        }
        let created: TextTyper
        do {
            created = try TextTyper(text, allowMultiline: allowMultiline, coalesceShift: coalesceShift, mode: mode)
        } catch {
            let message = error.localizedDescription
            DispatchQueue.main.async { onComplete(.failed(fallbackProgress, message)) }
            return
        }
        typer = created
        progressHandler = onProgress
        completionHandler = onComplete
        typingLEDCheckInterval = max(1, ledCheckInterval)
        typingCharsSinceLEDCheck = 0
        typingRestoringNumLock = false
        typingNumLockSequence = nil
        let progress = created.progress
        report(progress)
        if progress.totalCount == 0 {
            completeText(.completed(progress))
            return
        }
        typingLEDs = TypingLEDPolicy(lastLetterPosition: created.lastLetterPosition)
        typingStage = .release
        if machine.snapshot.queuedFrames == 0 { pullText() }
    }

    private func stopForCapsLock() -> Bool {
        guard let progress = typer?.progress, let leds = machine.leds,
              typingLEDs?.blocked(by: leds, progress: progress) == true else { return false }
        completeText(.failed(progress, "被控机的 Caps Lock 已开启，剩余文本含英文字母，已停止键入。"))
        apply(machine.resetInput(now: now))
        return true
    }

    private func pullText() {
        guard videoLive else { videoLost(); return }
        switch typingStage {
        case .release:
            typingStage = .requestLEDs
            apply(machine.resetInput(now: now))
        case .requestLEDs, .interCharLEDs:
            // Cached LEDs can predate the confirmation sheet or a local Caps Lock key.
            typingStage = .checkingLEDs
            apply(machine.enqueue(.probe, now: now))
        case .checkingLEDs:
            guard !stopForCapsLock() else { return }
            if typer?.containsAltGBK == true, machine.leds?.numLock == false, !typingRestoringNumLock {
                typingRestoringNumLock = true
                typingStage = .enableNumLockDown
                typingNumLockSequence = machine.nextKeyboardSequence
                apply(machine.enqueue(.keyboard(KeyboardReport(keys: [TextTyper.numLockUsage])), now: now))
                return
            }
            typingStage = .typing
            pullText()
        case .enableNumLockDown, .restoreNumLockDown:
            break
        case .enableNumLockUp:
            typingNumLockSequence = machine.nextKeyboardSequence
            apply(machine.enqueue(.keyboard(KeyboardReport()), now: now))
        case .verifyNumLock:
            typingStage = .typing
            apply(machine.enqueue(.probe, now: now))
        case .typing:
            guard !stopForCapsLock() else { return }
            if typer?.isFinished == true {
                if typingRestoringNumLock {
                    typingRestoringNumLock = false
                    typingStage = .restoreNumLockDown
                    typingNumLockSequence = machine.nextKeyboardSequence
                    apply(machine.enqueue(.keyboard(KeyboardReport(keys: [TextTyper.numLockUsage])), now: now))
                } else {
                    // An ACK has no sequence number. Check a different command before
                    // declaring success so a duplicate cannot mask a late C2.
                    typingStage = .finishing
                    apply(machine.enqueue(.probe, now: now))
                }
            } else if let report = typer?.nextReport(sequence: machine.nextKeyboardSequence) {
                apply(machine.enqueue(.keyboard(report), now: now))
            }
        case .restoreNumLockUp:
            typingNumLockSequence = machine.nextKeyboardSequence
            apply(machine.enqueue(.keyboard(KeyboardReport()), now: now))
        case .finishing:
            if let progress = typer?.progress { completeText(.completed(progress)) }
        }
    }

    private func report(_ value: TextTypingProgress) {
        if let progressHandler { DispatchQueue.main.async { progressHandler(value) } }
    }

    private func cancelText() {
        if let progress = typer?.cancel() { completeText(.cancelled(progress)) }
    }

    private func completeText(_ result: TextTypingResult) {
        if let completionHandler { DispatchQueue.main.async { completionHandler(result) } }
        typer = nil
        progressHandler = nil
        completionHandler = nil
        typingLEDs = nil
        typingLEDCheckInterval = 1
        typingCharsSinceLEDCheck = 0
        typingRestoringNumLock = false
        typingNumLockSequence = nil
        typingStage = .release
    }
}

private final class CH340Monitor {
    static func available() -> [String] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOSerialBSDServiceValue),
                                           &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var paths: [String] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            func property(_ key: String) -> Any? {
                IORegistryEntrySearchCFProperty(entry, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                    IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
            }
            if (property("idVendor") as? NSNumber)?.intValue == 0x1A86,
               (property("idProduct") as? NSNumber)?.intValue == 0x7523,
               let path = property(kIOCalloutDeviceKey) as? String {
                paths.append(path)
            }
        }
        return paths.sorted()
    }

    private let notification: IONotificationPortRef
    private var iterators: [io_iterator_t] = []
    private let changed: () -> Void

    init?(queue: DispatchQueue, changed: @escaping () -> Void) {
        guard let notification = IONotificationPortCreate(kIOMainPortDefault) else { return nil }
        self.notification = notification
        self.changed = changed
        IONotificationPortSetDispatchQueue(notification, queue)
        for name in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            let result = IOServiceAddMatchingNotification(notification, name,
                IOServiceMatching(kIOSerialBSDServiceValue), { context, iterator in
                    guard let context else { return }
                    let monitor = Unmanaged<CH340Monitor>.fromOpaque(context).takeUnretainedValue()
                    CH340Monitor.drain(iterator)
                    // Recheck VID/PID and the saved callout path on both events.
                    monitor.changed()
                }, Unmanaged.passUnretained(self).toOpaque(), &iterator)
            guard result == KERN_SUCCESS else {
                stop()
                return nil
            }
            iterators.append(iterator)
            Self.drain(iterator)
        }
    }

    private static func drain(_ iterator: io_iterator_t) {
        while case let entry = IOIteratorNext(iterator), entry != 0 { IOObjectRelease(entry) }
    }

    func stop() {
        IONotificationPortSetDispatchQueue(notification, nil)
        for iterator in iterators { IOObjectRelease(iterator) }
        iterators.removeAll()
        IONotificationPortDestroy(notification)
    }
}
