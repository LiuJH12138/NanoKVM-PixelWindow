enum SerialPhase: Equatable {
    case disconnected, connecting, verifying, waitingForTarget, neutralizing, ready, closing
    case failed(String)

    var connected: Bool {
        switch self {
        case .disconnected, .connecting, .failed: return false
        default: return true
        }
    }
}

enum SerialFrame: Equatable {
    case keyboard(KeyboardReport)
    case mouseButton(AbsoluteMouseReport)
    case mouseMotion(AbsoluteMouseReport)
    case wheel(AbsoluteMouseReport)
    case probe, releaseAllKeyboard, releaseAllMouse

    fileprivate var keyboardReport: KeyboardReport? {
        switch self {
        case .keyboard(let report): return report
        case .releaseAllKeyboard: return KeyboardReport()
        default: return nil
        }
    }

    fileprivate func mouseReport(at pointer: AbsoluteMouseReport) -> AbsoluteMouseReport? {
        switch self {
        case .mouseButton(let r), .mouseMotion(let r), .wheel(let r): return r
        case .releaseAllMouse: return pointer.released
        default: return nil
        }
    }

    fileprivate func encode(at pointer: AbsoluteMouseReport) -> [UInt8] {
        if let keyboardReport { return SerialCodec.encodeKeyboard(keyboardReport) }
        if let mouse = mouseReport(at: pointer) { return SerialCodec.encodeMouse(mouse) }
        return SerialCodec.encodeGetInfo()
    }

    fileprivate func isCancelled(by release: SerialFrame) -> Bool {
        switch self {
        case .keyboard: return release == .releaseAllKeyboard
        case .mouseButton, .mouseMotion, .wheel: return release == .releaseAllMouse
        default: return false
        }
    }
}

struct SerialMachineSnapshot: Equatable {
    let phase: SerialPhase
    let targetAttached: Bool
    let leds: KeyboardLEDs?
    let queuedFrames: Int
    let error: String
    let lastInputWarning: String?
    let lastReleaseConfirmed: Bool?
    var connected: Bool { phase.connected }
    var ready: Bool { phase == .ready }
}

enum SerialAction: Equatable {
    case write(bytes: [UInt8])
    case scheduleTimer(deadlineNs: UInt64)
    case closePort(reason: String?)
    case notifySnapshot(SerialMachineSnapshot)
    case didFinishGracefulClose
    case didAcknowledgeKeyboard(sequence: UInt64)
}

/// All times are absolute, monotonic nanoseconds. Only didWrite reports bytes
/// accepted by the OS. A write request alone does not move the pointer or clock.
struct SerialMachine {
    static let maxQueue = 512
    static let closeLimitNs: UInt64 = 350_000_000
    private static let timeoutNs: UInt64 = 500_000_000
    private static let probeIntervalNs: UInt64 = 500_000_000
    private static let maxProbeIntervalNs: UInt64 = 2_000_000_000

    private struct Item {
        let frame: SerialFrame
        var sequence: UInt64?
    }

    private struct Flight {
        let item: Item
        let bytes: [UInt8]
        var deadline: UInt64
        var offset = 0
        var blocked = false
        var awaitingReply: Bool { offset == bytes.count }
    }

    /// Keep half the budget for neutral reports, even if the previous ACK
    /// disappears. Never abandon a partially written packet on the wire.
    private struct ReleaseWindow {
        let oldReplyBy: UInt64
        let keyboardReplyBy: UInt64
        let deadline: UInt64
        var uncertain = false
    }

    private(set) var phase: SerialPhase = .disconnected
    private(set) var targetAttached = false
    private(set) var leds: KeyboardLEDs?
    private(set) var lastWrittenPointer = AbsoluteMouseReport(x: 2048, y: 2048)
    private(set) var lastAcknowledgedPointer = AbsoluteMouseReport(x: 2048, y: 2048)
    private(set) var nextKeyboardSequence: UInt64 = 1
    private var error = ""
    private(set) var lastInputWarning: String?
    private(set) var lastReleaseConfirmed: Bool?
    private var queue: [Item] = []
    // Releases have two dedicated slots, independent of the business queue.
    private var releases: [SerialFrame] = []
    private var flight: Flight?
    private var parser = SerialReplyParser()
    // Positive replies belong to one write. A failure can arrive after a
    // duplicate ACK or straddle the next write, so keep a continuous decoder.
    private var statusParser = SerialReplyParser()
    private var closeDeadline: UInt64?
    private var releaseWindow: ReleaseWindow?
    private var requestedProbe = false
    private var nextProbe: UInt64 = 0
    private var latestProbe: UInt64 = 0
    private var nextFrame: UInt64 = 0
    private var keyboardReady: UInt64 = 0
    private var releasedUntil: [UInt8: UInt64] = [:]
    private var writtenKeyboard = KeyboardReport()
    private var lastWrittenFrame: SerialFrame?
    private var lastSnapshot: SerialMachineSnapshot?
    private var scheduled: UInt64?

    var queuedBusinessFrames: Int { queue.count }
    var writingKeyboardSequence: UInt64? { flight?.item.sequence }
    var mayWriteWhileOffline: Bool {
        guard let flight else { return false }
        return flight.offset > 0 || flight.item.frame == .releaseAllKeyboard || flight.item.frame == .releaseAllMouse
    }
    var snapshot: SerialMachineSnapshot {
        SerialMachineSnapshot(phase: phase, targetAttached: targetAttached, leds: leds,
                              queuedFrames: queue.count + releases.count + (flight == nil ? 0 : 1) + (requestedProbe ? 1 : 0),
                              error: error, lastInputWarning: lastInputWarning, lastReleaseConfirmed: lastReleaseConfirmed)
    }

    private func after(_ now: UInt64, _ interval: UInt64) -> UInt64 {
        now + min(interval, UInt64.max - now)
    }

    private var mergeableTail: SerialFrame? {
        if let last = queue.last { return last.frame }
        guard releases.isEmpty, let flight, flight.blocked, flight.offset == 0 else { return nil }
        return flight.item.frame
    }

    private mutating func replaceTail(_ item: Item) {
        if !queue.isEmpty {
            queue[queue.count - 1] = item
        } else if let current = flight {
            // EAGAIN left every byte untouched. Keep the original stall
            // deadline even if motion events keep coming in.
            flight = Flight(item: item, bytes: item.frame.encode(at: lastWrittenPointer),
                            deadline: current.deadline, blocked: true)
        }
    }

    mutating func beginConnecting() -> [SerialAction] {
        guard !phase.connected else { return [] }
        resetConnection(keepPointer: true)
        phase = .connecting
        return notifications()
    }

    private mutating func resetConnection(keepPointer: Bool) {
        var fresh = SerialMachine()
        fresh.lastInputWarning = lastInputWarning
        if keepPointer {
            fresh.lastWrittenPointer = lastWrittenPointer
            fresh.lastAcknowledgedPointer = lastAcknowledgedPointer
        }
        self = fresh
    }

    mutating func didOpen(now: UInt64, samePort: Bool = false) -> [SerialAction] {
        guard !phase.connected else { return [] }
        resetConnection(keepPointer: samePort)
        phase = .verifying
        return advance(now)
    }

    mutating func clearInputWarning() -> [SerialAction] {
        if phase == .ready, error == lastInputWarning { error = "" }
        lastInputWarning = nil
        return notifications()
    }

    mutating func enqueue(_ frame: SerialFrame, now: UInt64) -> [SerialAction] {
        if let expired = expire(now) { return expired }
        guard phase == .ready else { return [] }
        var item = Item(frame: frame)
        switch frame {
        case .probe:
            requestedProbe = true
            return advance(now)
        case .releaseAllKeyboard, .releaseAllMouse:
            // A priority release must never be followed by an older queued
            // press. Leave the other device's work and any started packet alone.
            queue.removeAll { $0.frame.isCancelled(by: frame) }
            if let current = flight, current.offset == 0, current.item.frame.isCancelled(by: frame) {
                flight = nil
            }
            if flight?.item.frame != frame && !releases.contains(frame) { releases.append(frame) }
            return advance(now)
        case .keyboard:
            let tail = queue.last?.frame ?? releases.last ?? flight?.item.frame ?? lastWrittenFrame
            guard tail != frame else { return [] }
            item.sequence = nextKeyboardSequence
            nextKeyboardSequence &+= 1
        case .mouseMotion(let r):
            if case .mouseMotion(let previous) = mergeableTail, previous.buttons == r.buttons {
                replaceTail(item)
                return advance(now)
            }
        case .wheel(let r):
            guard r.wheel != 0 else { return [] }
            if case .wheel(let previous) = mergeableTail,
               previous.released == r.released, previous.buttons == r.buttons,
               (previous.wheel > 0) == (r.wheel > 0) {
                let sum = Int(previous.wheel) + Int(r.wheel)
                let merged = AbsoluteMouseReport(x: r.x, y: r.y, buttons: r.buttons, wheel: sum)
                replaceTail(Item(frame: .wheel(merged)))
                let rest = sum - Int(merged.wheel)
                if rest == 0 { return advance(now) }
                item = Item(frame: .wheel(AbsoluteMouseReport(x: r.x, y: r.y, buttons: r.buttons, wheel: rest)))
            }
        case .mouseButton:
            break
        }
        guard queue.count < Self.maxQueue else {
            error = "键鼠输入积压，已停止未发送的输入并释放键鼠。请检查输入是否完整。"
            lastInputWarning = error
            phase = .neutralizing
            requestRelease(now: now)
            return advance(now)
        }
        error = ""
        queue.append(item)
        return advance(now)
    }

    private mutating func reserveReleases() {
        queue.removeAll(keepingCapacity: true)
        requestedProbe = false
        // A focus reset can immediately precede window close. Reuse any
        // release already in progress, without restarting its deadline.
        if flight?.item.frame == .releaseAllKeyboard {
            releases = [.releaseAllMouse]
            return
        }
        if flight?.item.frame == .releaseAllMouse && writtenKeyboard == KeyboardReport() {
            releases.removeAll()
            return
        }
        // Preserve a partially written packet or outstanding ACK. A release
        // mouse packet resolves its position only when it reaches the wire.
        if flight?.offset == 0 { flight = nil }
        releases = [.releaseAllKeyboard, .releaseAllMouse]
    }

    private mutating func requestRelease(now: UInt64) {
        let end = min(releaseWindow?.deadline ?? .max, closeDeadline ?? after(now, Self.closeLimitNs))
        if releaseWindow?.deadline != end {
            let budget = end - min(now, end)
            releaseWindow = ReleaseWindow(oldReplyBy: now + budget / 2, keyboardReplyBy: end - budget / 4,
                                          deadline: end, uncertain: releaseWindow?.uncertain ?? false)
        }
        lastReleaseConfirmed = nil
        reserveReleases()
    }

    private var fallbackTime: UInt64? {
        guard let window = releaseWindow, let flight, flight.awaitingReply, let next = releases.first else { return nil }
        let deadline = next == .releaseAllKeyboard ? window.oldReplyBy : window.keyboardReplyBy
        return min(deadline, flight.deadline)
    }

    mutating func resetInput(now: UInt64) -> [SerialAction] {
        guard phase == .ready else { return [] }
        requestRelease(now: now)
        return advance(now)
    }

    mutating func beginGracefulClose(now: UInt64, timeoutNs: UInt64 = Self.closeLimitNs) -> [SerialAction] {
        let deadline = after(now, min(timeoutNs, Self.closeLimitNs))
        if let current = closeDeadline {
            closeDeadline = min(current, deadline)
        } else {
            phase = .closing
            closeDeadline = deadline
            lastReleaseConfirmed = nil
            // Never send HID to an unverified chip or a detached target.
            guard targetAttached else { return finish(nil) }
        }
        requestRelease(now: now)
        return advance(now)
    }

    mutating func fail(_ reason: String) -> [SerialAction] { finish(reason) }

    private mutating func finish(_ reason: String?) -> [SerialAction] {
        let closing = phase == .closing
        if let reason, lastInputWarning == nil,
           releaseWindow != nil || !queue.isEmpty || writtenKeyboard != KeyboardReport() ||
           (phase == .ready && flight != nil && flight?.item.frame != .probe) {
            lastInputWarning = reason
        }
        phase = reason.map(SerialPhase.failed) ?? .disconnected
        error = reason ?? ""
        flight = nil
        queue.removeAll()
        releases.removeAll()
        closeDeadline = nil
        requestedProbe = false
        if releaseWindow != nil { lastReleaseConfirmed = false }
        releaseWindow = nil
        scheduled = nil
        targetAttached = false
        leds = nil
        parser.discardBuffer()
        statusParser.discardBuffer()
        var actions = notifications()
        actions.append(.closePort(reason: reason))
        if closing { actions.append(.didFinishGracefulClose) }
        return actions
    }

    private mutating func expire(_ now: UInt64) -> [SerialAction]? {
        if let window = releaseWindow, now >= window.deadline {
            return finish(phase == .closing ? "关闭超时，未能确认键鼠已全部释放。" : "释放超时，未能确认键鼠已全部释放。")
        }
        if let fallbackTime, now >= fallbackTime {
            // A late ACK could be for the abandoned command. Do not report
            // success or replay queued input on this ambiguous connection.
            releaseWindow?.uncertain = true
            flight = nil
            parser.discardBuffer()
            queue.removeAll()
            return advance(now)
        }
        if let flight, now >= flight.deadline {
            return finish(flight.awaitingReply
                          ? "键鼠设备未确认输入，输入可能未完成。请检查连接后重连。"
                          : "键鼠发送停滞，输入可能未完成。请检查连接后重连。")
        }
        return nil
    }

    mutating func timerFired(now: UInt64) -> [SerialAction] {
        scheduled = nil
        return advance(now)
    }

    /// Called only after the OS reported the previously blocked fd writable.
    mutating func writable(now: UInt64) -> [SerialAction] {
        advance(now, requestWrite: true)
    }

    mutating func didWrite(count: Int, now: UInt64) -> [SerialAction] {
        if let expired = expire(now) { return expired }
        guard var current = flight, !current.awaitingReply else { return [] }
        guard count >= 0, count <= current.bytes.count - current.offset else {
            return fail("串口写入长度异常，输入可能未完成。")
        }
        if count == 0 {
            flight?.blocked = true
            return advance(now)
        }
        current.blocked = false
        current.offset += count
        current.deadline = after(now, Self.timeoutNs)
        flight = current
        guard current.awaitingReply else { return advance(now, requestWrite: true) }
        parser.discardBuffer()
        let frame = current.item.frame
        lastWrittenFrame = frame
        nextFrame = after(now, 10_000_000)
        if let keyboard = frame.keyboardReport {
            // A UART ACK can precede the next target USB polling cycle.
            if keyboard.keys.contains(where: { !writtenKeyboard.keys.contains($0) }) {
                keyboardReady = after(now, 24_000_000)
            }
            for key in writtenKeyboard.keys where !keyboard.keys.contains(key) {
                releasedUntil[key] = after(now, 12_000_000)
            }
            writtenKeyboard = keyboard
        } else if let mouse = frame.mouseReport(at: lastWrittenPointer) {
            lastWrittenPointer = mouse.released
        } else {
            nextProbe = after(now, Self.probeIntervalNs)
            latestProbe = after(now, Self.maxProbeIntervalNs)
        }
        return advance(now)
    }

    mutating func receive<S: Sequence>(_ bytes: S, now: UInt64) -> [SerialAction] where S.Element == UInt8 {
        guard phase.connected else { return [] }
        let data = Array(bytes)
        let status = statusParser.append(data)
        for case .error(_, let code) in status {
            return fail("键鼠设备返回错误 \(code)，输入可能未完成。请检查后重连。")
        }
        if let expired = expire(now) { return expired }
        // A valid LED update can also arrive between transactions. Only the
        // solicited GET_INFO below is allowed to establish a connection.
        if phase == .ready && flight?.item.frame != .probe {
            for case .info(let attached, let flags) in status {
                guard attached else { return fail("Target USB 已断开，输入可能未完成。") }
                leds = flags
            }
        }
        guard let current = flight, current.awaitingReply else {
            parser.discardBuffer()
            return notifications()
        }
        // No sequence field exists on the wire. Only one non-probe reply from
        // this batch belongs to this write, including when an ACK is split.
        // For GET_INFO probes, process all info frames in the read burst so a
        // later LED or detach update in the same burst is never dropped.
        let parsedReplies = parser.append(data)
        let matchingReplies = parsedReplies.filter { $0.command == current.bytes[3] }
        guard let firstMatch = matchingReplies.first else {
            return notifications()
        }
        parser.discardBuffer()
        flight = nil
        var actions: [SerialAction] = []
        switch firstMatch {
        case .error(_, let code):
            return fail("键鼠设备返回错误 \(code)，输入可能未完成。请检查后重连。")
        case .info:
            var attached = true
            var latestFlags: KeyboardLEDs?
            for match in matchingReplies {
                if case .error(_, let code) = match {
                    return fail("键鼠设备返回错误 \(code)，输入可能未完成。请检查后重连。")
                }
                if case .info(let isAttached, let flags) = match {
                    latestFlags = flags
                    if !isAttached {
                        attached = false
                        break
                    }
                }
            }
            targetAttached = attached
            if let latestFlags { leds = latestFlags }
            if !attached {
                if phase == .closing { return finish("Target USB 已断开，无法确认键鼠释放。") }
                if releaseWindow != nil { lastReleaseConfirmed = false }
                releaseWindow = nil
                requestedProbe = false
                phase = .waitingForTarget
                queue.removeAll()
                releases.removeAll()
                error = "等待被控机的 Target USB 连接。"
            } else if phase == .verifying || phase == .waitingForTarget {
                error = ""
                phase = .neutralizing
                reserveReleases()
            }
        case .ack:
            if let sequence = current.item.sequence {
                actions.append(.didAcknowledgeKeyboard(sequence: sequence))
            }
            if current.item.frame.mouseReport(at: lastWrittenPointer) != nil {
                lastAcknowledgedPointer = lastWrittenPointer
            }
            if phase == .neutralizing && releases.isEmpty { phase = .ready }
        }
        return actions + advance(now)
    }

    private func earliestWrite(_ frame: SerialFrame) -> UInt64 {
        guard let keyboard = frame.keyboardReport else { return nextFrame }
        return keyboard.keys.reduce(max(nextFrame, keyboardReady)) { max($0, releasedUntil[$1] ?? 0) }
    }

    private mutating func notifications() -> [SerialAction] {
        let value = snapshot
        guard value != lastSnapshot else { return [] }
        lastSnapshot = value
        return [.notifySnapshot(value)]
    }

    private mutating func schedule(_ deadline: UInt64) -> [SerialAction] {
        let limit = min(deadline, releaseWindow?.deadline ?? .max, fallbackTime ?? .max)
        var actions = notifications()
        if scheduled != limit {
            scheduled = limit
            actions.append(.scheduleTimer(deadlineNs: limit))
        }
        return actions
    }

    private mutating func advance(_ now: UInt64, requestWrite: Bool = false) -> [SerialAction] {
        if let expired = expire(now) { return expired }
        guard phase.connected else { return [] }
        if let flight {
            var actions = schedule(flight.deadline)
            if requestWrite && !flight.awaitingReply {
                actions.append(.write(bytes: Array(flight.bytes.dropFirst(flight.offset))))
            }
            return actions
        }

        if releases.isEmpty, let window = releaseWindow {
            if window.uncertain {
                return finish("键鼠确认超时，已尝试释放，无法确认键鼠已全部释放。请检查连接后重连。")
            }
            lastReleaseConfirmed = true
            releaseWindow = nil
        }

        // Reserve a full ACK window before the two-second probe limit.
        // Never put a probe between keyDown and keyUp, even when overdue.
        let neutral = writtenKeyboard == KeyboardReport()
        let canProbe = phase != .ready || (neutral && queue.first?.frame.keyboardReport != KeyboardReport())
        let item: Item
        if let release = releases.first {
            guard now >= earliestWrite(release) else { return schedule(earliestWrite(release)) }
            releases.removeFirst()
            item = Item(frame: release)
        } else if phase == .closing {
            return finish(nil)
        } else if let first = queue.first, phase == .ready,
                  !canProbe || (!requestedProbe && after(max(now, earliestWrite(first.frame)), Self.timeoutNs) < latestProbe) {
            let due = earliestWrite(first.frame)
            guard now >= due else { return schedule(due) }
            item = queue.removeFirst()
        } else {
            guard canProbe else { return notifications() }
            let due = requestedProbe ? nextFrame : max(nextFrame, nextProbe)
            guard now >= due else { return schedule(due) }
            requestedProbe = false
            item = Item(frame: .probe)
        }
        let bytes = item.frame.encode(at: lastWrittenPointer)
        let deadline = after(now, Self.timeoutNs)
        flight = Flight(item: item, bytes: bytes, deadline: deadline)
        return schedule(deadline) + [.write(bytes: bytes)]
    }
}
