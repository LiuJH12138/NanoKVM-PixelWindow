enum InputSerialChecks {
    private static let ms: UInt64 = 1_000_000

    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static func expect(_ value: @autoclosure () -> Bool, _ label: String,
                               line: Int = #line) throws {
        if !value() { throw Failure(description: "InputSerialChecks.swift:\(line) \(label)") }
    }

    static func runAll() throws {
        try codec()
        try timingAndOwnership()
        try lateErrorsAndProbeOrder()
        try queueAndPointer()
        try closeAndRecovery()
        try lostAcknowledgement()
        try modifierAndKeyboard()
        try commandAndMouseOwnership()
        try routingAndGestures()
        try typing()
    }

    private static func packet(_ command: UInt8, _ data: [UInt8]) -> [UInt8] {
        var bytes: [UInt8] = [0x57, 0xAB, 0, command, UInt8(data.count)] + data
        bytes.append(bytes.reduce(0, &+))
        return bytes
    }

    private static func info(_ attached: UInt8, leds: UInt8 = 0, version: UInt8 = 0x30) -> [UInt8] {
        packet(0x81, [version, attached, leds, 0, 0, 0, 0, 0])
    }

    private static let keyACK = packet(0x82, [0])
    private static let mouseACK = packet(0x84, [0])
    private static let down = SerialFrame.keyboard(KeyboardReport(keys: [4]))
    private static let up = SerialFrame.keyboard(KeyboardReport())

    private static func codec() throws {
        try expect(SerialCodec.encodeGetInfo() == [0x57, 0xAB, 0, 1, 0, 3], "GET_INFO checksum")
        let one = KeyboardReport(modifiers: 3, keys: [4])
        try expect(SerialCodec.encodeKeyboard(one) == [0x57, 0xAB, 0, 2, 8, 3, 0, 4, 0, 0, 0, 0, 0, 0x13],
                   "keyboard payload and checksum")
        try expect(KeyboardReport(keys: [1, 2, 3, 4, 5, 6, 7]).keys == [1, 2, 3, 4, 5, 6], "6KRO packet")
        let mouse = AbsoluteMouseReport(x: 0x123, y: 0xFFFF, buttons: 0xFF, wheel: Int8.min)
        try expect(SerialCodec.encodeMouse(mouse) == [0x57, 0xAB, 0, 4, 7, 2, 7, 0x23, 1, 0xFF, 0x0F, 0x81, 0xC9],
                   "12-bit LE coordinates, buttons, wheel and checksum")
        for value in -300...300 {
            let encoded = SerialCodec.encodeMouse(AbsoluteMouseReport(x: 0, y: 0, wheel: value))
            try expect(encoded[11] != 0x80 && Int(Int8(bitPattern: encoded[11])) == max(-127, min(127, value)),
                       "wheel must never encode -128")
        }

        var parser = SerialReplyParser()
        let replies = info(1, leds: 7) + keyACK + mouseACK + packet(0xC2, [4])
        let expected: [SerialReply] = [.info(targetAttached: true, leds: KeyboardLEDs(raw: 7)),
                                       .ack(command: 2), .ack(command: 4), .error(command: 2, code: 4)]
        for split in 0...replies.count {
            let first = parser.append(replies.prefix(split))
            let second = parser.append(replies.dropFirst(split))
            try expect(first + second == expected, "fragment/coalescing boundary \(split)")
        }
        let flags = KeyboardLEDs(raw: 0xFD)
        try expect(flags.numLock && !flags.capsLock && flags.scrollLock && KeyboardLEDs(raw: 2).capsLock, "LED bits")
        for value: UInt8 in [0, 1, 2] {
            try expect(parser.append(info(value, leds: 2)) == [.info(targetAttached: value == 1, leds: KeyboardLEDs(raw: 2))],
                       "USB enumeration \(value)")
        }
        try expect(parser.append(info(1, version: 0x2F)).isEmpty, "invalid chip version")
        try expect(parser.append(packet(0xC1, [8]) + packet(0x84, [1])) ==
                   [.error(command: 1, code: 8), .error(command: 4, code: 1)], "negative and status ACK")
        var badChecksum = keyACK
        badChecksum[6] ^= 1
        var badAddress = keyACK
        badAddress[2] = 1
        badAddress[6] &+= 1
        let bad = badChecksum + badAddress + packet(2, [0]) + packet(0x83, [0]) + packet(0x42, [0])
        try expect(parser.append(bad + keyACK) == [.ack(command: 2)], "header, address, direction and checksum")
        for (command, length): (UInt8, UInt8) in [(0x81, 0xFF), (0x82, 64), (0x84, 2), (0x81, 1),
                                                  (0xC2, 8), (0x82, 0), (0x81, 65)] {
            let prefix: [UInt8] = [0x57, 0x57, 0xAB, 0, command, length]
            try expect(parser.append(prefix + keyACK) == [.ack(command: 2)], "corrupt length \(length) blocked ACK")
        }
        try expect(parser.append(repeatElement(UInt8(0x57), count: 16_384)).isEmpty, "noise must be bounded")
        try expect(parser.append(keyACK.prefix(5)).isEmpty, "truncated packet")
        parser.discardBuffer()
        try expect(parser.append(keyACK.suffix(2)).isEmpty, "fragments crossed command boundary")
    }

    private static func write(_ actions: [SerialAction]) -> [UInt8]? {
        for case .write(let bytes) in actions { return bytes }
        return nil
    }

    private static func timer(_ actions: [SerialAction]) -> UInt64? {
        for case .scheduleTimer(let time) in actions { return time }
        return nil
    }

    private static func expectWrite(_ actions: [SerialAction], _ cmd: UInt8, line: Int = #line) throws -> [UInt8] {
        let packets = actions.compactMap { action -> [UInt8]? in
            if case .write(let bytes) = action { return bytes }
            return nil
        }
        guard packets.count == 1, packets[0].count >= 6, packets[0][3] == cmd else {
            throw Failure(description: "InputSerialChecks.swift:\(line) expected one command \(cmd), got \(actions)")
        }
        return packets[0]
    }

    @discardableResult
    private static func commit(_ machine: inout SerialMachine, _ packet: [UInt8], _ now: UInt64,
                               response: [UInt8]? = nil) throws -> [SerialAction] {
        try expect(write(machine.didWrite(count: packet.count, now: now)) == nil, "parallel write before ACK")
        let ack = response ?? (packet[3] == 1 ? info(1) : Self.packet(packet[3] | 0x80, [0]))
        return machine.receive(ack, now: now)
    }

    /// A ready machine has written its last neutral packet at t=20 ms.
    private static func ready() throws -> SerialMachine {
        var m = SerialMachine()
        _ = m.beginConnecting()
        try expect(m.phase == .connecting && !m.snapshot.connected, "connecting")
        let verify = try expectWrite(m.didOpen(now: 0), 1)
        try expect(m.phase == .verifying && m.snapshot.connected && !m.snapshot.ready, "verification first")
        try expect(m.enqueue(down, now: 0).isEmpty, "pre-verification input accepted")
        let a = try commit(&m, verify, 0, response: info(1, leds: 5))
        try expect(m.phase == .neutralizing && timer(a) == 10 * ms, "verification -> neutralization")
        let key = try expectWrite(m.timerFired(now: 10 * ms), 2)
        try expect(key[5...12].allSatisfy { $0 == 0 }, "initial release keyboard")
        try commit(&m, key, 10 * ms)
        try expect(!m.snapshot.ready, "ready before mouse confirmation")
        let mouse = try expectWrite(m.timerFired(now: 20 * ms), 4)
        try expect(mouse[6] == 0 && mouse[11] == 0, "initial release mouse")
        try commit(&m, mouse, 20 * ms)
        try expect(m.phase == .ready && m.snapshot.leds == KeyboardLEDs(raw: 5), "ready after both ACKs")
        return m
    }

    /// Follow only the machine's own deadlines. No polling or wall clock.
    private static func drain(_ m: inout SerialMachine, from start: UInt64) throws -> [(UInt64, [UInt8])] {
        var time = start
        var actions = m.timerFired(now: time)
        var result: [(UInt64, [UInt8])] = []
        while m.snapshot.queuedFrames > 0 {
            if let bytes = write(actions) {
                result.append((time, bytes))
                actions = try commit(&m, bytes, time)
            } else if let due = timer(actions), due > time {
                time = due
                actions = m.timerFired(now: time)
            } else {
                throw Failure(description: "No forward progress at \(time) \(actions)")
            }
            try expect(result.count < 2_000 && m.phase.connected, "bounded drain")
        }
        return result
    }

    private static func timingAndOwnership() throws {
        var m = try ready()
        for frame in [down, down, up, up, down, up, down, up, down, up] { _ = m.enqueue(frame, now: 20 * ms) }
        try expect(m.queuedBusinessFrames == 8, "deduplicate only adjacent identical reports")
        try expect(write(m.timerFired(now: 30 * ms - 1)) == nil, "10 ms minus one ns")
        let first = try expectWrite(m.timerFired(now: 30 * ms), 2)
        _ = m.didWrite(count: first.count, now: 30 * ms)
        try expect(write(m.timerFired(now: 40 * ms)) == nil, "in-flight keyboard ACK gate")
        try expect(m.receive(mouseACK, now: 41 * ms).isEmpty, "wrong command ACK")
        let duplicate = keyACK + keyACK + keyACK.prefix(5)
        let confirmed = m.receive(duplicate, now: 42 * ms)
        try expect(confirmed.contains(.didAcknowledgeKeyboard(sequence: 1)) &&
                   !confirmed.contains(.didAcknowledgeKeyboard(sequence: 2)), "duplicate ACK")
        try expect(write(m.timerFired(now: 53 * ms)) == nil, "23 ms hold")
        try expect(write(m.timerFired(now: 54 * ms - 1)) == nil, "24 ms minus one ns")
        let release = try expectWrite(m.timerFired(now: 54 * ms), 2)
        try expect(release[7] == 0, "24 ms release lost")
        _ = m.didWrite(count: release.count, now: 54 * ms)
        try expect(m.receive(keyACK.suffix(2), now: 54 * ms).isEmpty, "stale partial ACK")
        let released = m.receive(keyACK, now: 54 * ms)
        try expect(released.contains(.didAcknowledgeKeyboard(sequence: 2)), "wrong sequence after duplicate ACK")
        try expect(write(m.timerFired(now: 66 * ms - 1)) == nil, "same key released <12 ms")
        let rest = try drain(&m, from: 66 * ms)
        try expect(rest.map { $0.1[7] } == [4, 0, 4, 0, 4, 0], "aaaa transitions")
        try expect(rest.map { $0.0 / ms } == [66, 90, 102, 126, 138, 162], "same-key timing")

        m = try ready()
        for frame in [down, up, .keyboard(KeyboardReport(keys: [5]))] { _ = m.enqueue(frame, now: 20 * ms) }
        let different = try drain(&m, from: 20 * ms)
        try expect(different.map { $0.0 / ms } == [30, 54, 64], "different key needs only 10 ms")

        for delay: UInt64 in [500, 501] {
            m = try ready()
            let request = try expectWrite(m.enqueue(down, now: 30 * ms), 2)
            _ = m.didWrite(count: request.count, now: 30 * ms)
            _ = m.enqueue(up, now: 31 * ms)
            let late = m.receive(keyACK, now: (30 + delay) * ms)
            try expect(!m.snapshot.connected && m.snapshot.error.contains("未确认") && m.snapshot.queuedFrames == 0,
                       "late ACK at \(delay) ms")
            try expect(!late.contains(.didAcknowledgeKeyboard(sequence: 1)) && write(late) == nil, "late ACK accepted")
        }
        m = try ready()
        let request = try expectWrite(m.enqueue(down, now: 30 * ms), 2)
        _ = m.didWrite(count: request.count, now: 30 * ms)
        try expect(m.receive(keyACK, now: 530 * ms - 1).contains(.didAcknowledgeKeyboard(sequence: 1)),
                   "on-time ACK rejected")
        m = try ready()
        _ = m.enqueue(down, now: 30 * ms)
        _ = m.didWrite(count: 0, now: 31 * ms)
        try expect(write(m.writable(now: 530 * ms - 1)) != nil, "early write timeout")
        try expect(write(m.writable(now: 530 * ms)) == nil && !m.snapshot.connected, "write stall at 500 ms")
        m = try ready()
        let bad = try expectWrite(m.enqueue(down, now: 30 * ms), 2)
        try commit(&m, bad, 30 * ms, response: packet(0xC2, [7]))
        try expect(!m.snapshot.connected && m.snapshot.error.contains("7"), "error response did not disconnect")
    }

    private static func lateErrorsAndProbeOrder() throws {
        // No sequence numbers on the wire. The duplicate steals the up ACK;
        // the real negative reply must still fail, even with no active flight.
        for error in [packet(0xC2, [0xE6]), packet(0xC4, [0xE6])] {
            for split in 0..<error.count {
                var m = try ready()
                let press = try expectWrite(m.enqueue(down, now: 30 * ms), 2)
                try commit(&m, press, 30 * ms)
                let release = try expectWrite(m.enqueue(up, now: 54 * ms), 2)
                _ = m.didWrite(count: release.count, now: 54 * ms)
                _ = m.receive(keyACK + error.prefix(split), now: 55 * ms)
                try expect(m.snapshot.ready && m.snapshot.queuedFrames == 0, "duplicate ACK timing")
                _ = m.receive(error.dropFirst(split), now: 56 * ms)
                try expect(!m.snapshot.connected && m.snapshot.error.contains("230"), "late negative ACK ignored")
            }
        }
        var m = try ready()
        let press = try expectWrite(m.enqueue(down, now: 30 * ms), 2)
        _ = m.didWrite(count: press.count, now: 30 * ms)
        let error = packet(0xC2, [0xE6])
        _ = m.receive(keyACK + error.prefix(3), now: 31 * ms)
        let release = try expectWrite(m.enqueue(up, now: 54 * ms), 2)
        _ = m.didWrite(count: release.count, now: 54 * ms)
        _ = m.receive(error.dropFirst(3), now: 55 * ms)
        try expect(!m.snapshot.connected, "negative reply fragmented across write boundary")
        m = try ready()
        _ = m.enqueue(down, now: 30 * ms)
        _ = m.didWrite(count: press.count, now: 30 * ms)
        let rejected = m.receive(keyACK + packet(0xC4, [7]), now: 31 * ms)
        try expect(!m.snapshot.connected && !rejected.contains(.didAcknowledgeKeyboard(sequence: 1)),
                   "positive reply masked coalesced error")

        m = try ready()
        let held = try expectWrite(m.enqueue(down, now: 1_476 * ms), 2)
        try commit(&m, held, 1_476 * ms)
        _ = m.enqueue(up, now: 1_477 * ms)
        let immediate = try expectWrite(m.timerFired(now: 1_500 * ms), 2)
        try expect(immediate[7] == 0, "periodic probe delayed keyUp")
        let actions = try commit(&m, immediate, 1_500 * ms)
        try expect(timer(actions) == 1_510 * ms, "overdue probe not resumed after release")
        _ = try expectWrite(m.timerFired(now: 1_510 * ms), 1)
        m = try ready()
        _ = m.enqueue(down, now: 30 * ms)
        try commit(&m, held, 30 * ms)
        try expect(write(m.timerFired(now: 3_000 * ms)) == nil, "idle probe while holding a key")
    }

    private static func queueAndPointer() throws {
        for size in [256, SerialMachine.maxQueue, SerialMachine.maxQueue + 1] {
            var machine = try ready()
            for index in 0..<size { _ = machine.enqueue(index.isMultiple(of: 2) ? down : up, now: 20 * ms) }
            if size <= SerialMachine.maxQueue {
                try expect(machine.queuedBusinessFrames == size, "premature overflow")
                _ = machine.resetInput(now: 20 * ms)
            } else {
                try expect(machine.phase == .neutralizing && !machine.snapshot.error.isEmpty, "overflow must stop input")
            }
            try expect(machine.queuedBusinessFrames == 0 && machine.snapshot.queuedFrames == 2, "reserved releases")
            let packets = try drain(&machine, from: 20 * ms).map { $0.1 }
            try expect(packets.map { $0[3] } == [2, 4] && packets[0][7] == 0 && packets[1][6] == 0,
                       "release queue lost at \(size)")
            try expect(machine.phase == .ready, "overflow recovery")
            if size > SerialMachine.maxQueue {
                _ = machine.enqueue(.mouseMotion(AbsoluteMouseReport(x: 2, y: 3)), now: 50 * ms)
                try expect(machine.snapshot.lastInputWarning?.contains("积压") == true,
                           "motion silently cleared dropped-input warning")
                _ = machine.clearInputWarning()
                try expect(machine.snapshot.lastInputWarning == nil, "explicit acknowledgement did not clear warning")
            }
        }

        var m = try ready()
        let a = AbsoluteMouseReport(x: 3, y: 4, buttons: 1)
        let b = AbsoluteMouseReport(x: 5, y: 6, buttons: 1)
        let c = AbsoluteMouseReport(x: 7, y: 8, buttons: 2)
        for _ in 0..<(SerialMachine.maxQueue / 2) {
            _ = m.enqueue(down, now: 20 * ms)
            _ = m.enqueue(.mouseButton(a), now: 20 * ms)
        }
        _ = m.enqueue(.releaseAllKeyboard, now: 20 * ms)
        _ = m.enqueue(.releaseAllMouse, now: 20 * ms)
        let emergency = try drain(&m, from: 20 * ms)
        try expect(emergency.map { $0.1[3] } == [2, 4], "stale input replayed after explicit releases")

        m = try ready()
        _ = m.enqueue(.mouseMotion(a), now: 30 * ms)
        _ = m.didWrite(count: 0, now: 30 * ms)
        _ = m.enqueue(.mouseMotion(b), now: 31 * ms)
        try expect(write(m.writable(now: 32 * ms)) == SerialCodec.encodeMouse(b) && m.snapshot.queuedFrames == 1,
                   "wholly unwritten motion did not coalesce")
        _ = m.didWrite(count: 0, now: 32 * ms)
        _ = m.enqueue(.mouseMotion(a), now: 529 * ms)
        try expect(write(m.writable(now: 530 * ms)) == nil && !m.snapshot.connected, "motion extended stall timeout")
        m = try ready()
        let wheelStep = SerialFrame.wheel(AbsoluteMouseReport(x: 9, y: 10, wheel: -100))
        _ = m.enqueue(wheelStep, now: 30 * ms)
        _ = m.didWrite(count: 0, now: 30 * ms)
        _ = m.enqueue(wheelStep, now: 31 * ms)
        let firstWheel = try expectWrite(m.writable(now: 32 * ms), 4)
        try commit(&m, firstWheel, 32 * ms)
        let remainder = try drain(&m, from: 32 * ms)
        try expect(Int8(bitPattern: firstWheel[11]) == -127 && remainder.map { Int8(bitPattern: $0.1[11]) } == [-73],
                   "blocked wheel merge lost steps")
        m = try ready()
        for frame in [SerialFrame.mouseMotion(a), .mouseMotion(b), .mouseMotion(c), .mouseButton(c.released)] {
            _ = m.enqueue(frame, now: 20 * ms)
        }
        let moves = try drain(&m, from: 20 * ms)
        try expect(moves.map { $0.1 } == [b, c, c.released].map(SerialCodec.encodeMouse), "motion/button ordering")
        try expect(moves.map { $0.0 / ms } == [30, 40, 50], "motion timing")
        m = try ready()
        for step in [-100, -100, -100, 5, 6, -4] {
            _ = m.enqueue(.wheel(AbsoluteMouseReport(x: 7, y: 9, wheel: step)), now: 20 * ms)
        }
        _ = m.enqueue(.wheel(AbsoluteMouseReport(x: 7, y: 9, buttons: 1, wheel: -5)), now: 20 * ms)
        _ = m.enqueue(.wheel(AbsoluteMouseReport(x: 7, y: 8, buttons: 1, wheel: -6)), now: 20 * ms)
        let wheel = try drain(&m, from: 20 * ms).map { Int(Int8(bitPattern: $0.1[11])) }
        try expect(wheel == [-127, -127, -46, 11, -4, -5, -6] && wheel.reduce(0, +) == -304,
                   "lossless wheel merge \(wheel)")

        m = try ready()
        let started = try expectWrite(m.enqueue(.mouseMotion(a), now: 30 * ms), 4)
        let remaining = m.didWrite(count: 4, now: 30 * ms)
        try expect(write(remaining) == Array(started.dropFirst(4)), "partial write suffix")
        _ = m.enqueue(.mouseMotion(b), now: 30 * ms)
        _ = m.enqueue(.mouseMotion(c), now: 30 * ms)
        _ = m.resetInput(now: 30 * ms)
        try expect(write(m.writable(now: 31 * ms)) == Array(started.dropFirst(4)), "half-written mouse replaced")
        _ = m.didWrite(count: started.count - 4, now: 31 * ms)
        try expect(m.lastWrittenPointer == a.released && m.lastAcknowledgedPointer != a.released, "early pointer ACK")
        _ = m.receive(mouseACK, now: 31 * ms)
        try expect(m.lastAcknowledgedPointer == a.released, "pointer ACK missing")
        let releases = try drain(&m, from: 31 * ms)
        try expect(releases.map { $0.1[3] } == [2, 4] && releases.last?.1 == SerialCodec.encodeMouse(a.released),
                   "reset jumped to an unsent coordinate")
        for samePort in [true, false] {
            var restored = m
            _ = restored.fail("disconnect")
            _ = restored.beginConnecting()
            let verify = try expectWrite(restored.didOpen(now: 200 * ms, samePort: samePort), 1)
            try commit(&restored, verify, 200 * ms)
            let neutral = try drain(&restored, from: 200 * ms)
            let expected = samePort ? a.released : AbsoluteMouseReport(x: 2048, y: 2048)
            try expect(neutral.last?.1 == SerialCodec.encodeMouse(expected), "wrong pointer after reconnect \(samePort)")
        }
    }

    private static func lostAcknowledgement() throws {
        for close in [false, true] {
            var m = try ready()
            let press = try expectWrite(m.enqueue(down, now: 30 * ms), 2)
            _ = m.didWrite(count: press.count, now: 30 * ms)
            _ = m.enqueue(.keyboard(KeyboardReport(keys: [5])), now: 31 * ms)
            let begin = close ? m.beginGracefulClose(now: 32 * ms) : m.resetInput(now: 32 * ms)
            try expect(timer(begin) == 207 * ms && m.queuedBusinessFrames == 0, "missing half-window timer")
            try expect(write(m.timerFired(now: 207 * ms - 1)) == nil, "forced release too early")
            let release = try expectWrite(m.timerFired(now: 207 * ms), 2)
            try expect(release[5...12].allSatisfy { $0 == 0 }, "lost ACK replayed press")
            let next = m.didWrite(count: release.count, now: 207 * ms)
            guard let due = timer(next), due < 382 * ms else { throw Failure(description: "no time left for mouse") }
            let mouse = try expectWrite(m.timerFired(now: due), 4)
            try expect(mouse[6] == 0 && mouse[11] == 0, "release missing after second lost ACK")
            _ = m.didWrite(count: mouse.count, now: due)
            let result = m.receive(mouseACK, now: due + ms)
            try expect(m.snapshot.lastReleaseConfirmed == false && !m.snapshot.connected &&
                       result.contains(.didFinishGracefulClose) == close, "unverified release reported success")
        }
        var m = try ready()
        _ = m.resetInput(now: 21 * ms)
        _ = try drain(&m, from: 21 * ms)
        try expect(m.snapshot.lastReleaseConfirmed == true, "acknowledged release not reported")
        // A timeout on the prior command must not consume the remaining release window.
        let held = try expectWrite(m.enqueue(down, now: 60 * ms), 2)
        _ = m.didWrite(count: held.count, now: 60 * ms)
        _ = m.beginGracefulClose(now: 559 * ms)
        let forced = try expectWrite(m.timerFired(now: 560 * ms), 2)
        try expect(forced[7] == 0, "prior watchdog closed without a release")
    }

    private static func closeAndRecovery() throws {
        var m = try ready()
        let key = try expectWrite(m.enqueue(down, now: 30 * ms), 2)
        _ = m.didWrite(count: 5, now: 30 * ms)
        _ = m.enqueue(.keyboard(KeyboardReport(keys: [5])), now: 31 * ms)
        let began = m.beginGracefulClose(now: 32 * ms)
        try expect(m.phase == .closing && timer(began) == 382 * ms, "close deadline")
        try expect(m.enqueue(down, now: 33 * ms).isEmpty, "new business while closing")
        try expect(write(m.writable(now: 33 * ms)) == Array(key.dropFirst(5)), "half-written packet abandoned")
        _ = m.didWrite(count: key.count - 5, now: 33 * ms)
        _ = m.receive(keyACK, now: 34 * ms)
        let release = try expectWrite(m.timerFired(now: 57 * ms), 2)
        try expect(release[5...12].allSatisfy { $0 == 0 }, "unstarted key survived close")
        _ = m.didWrite(count: release.count, now: 57 * ms)
        try expect(write(m.timerFired(now: 67 * ms)) == nil, "mouse before keyboard ACK")
        let mouse = try expectWrite(m.receive(keyACK, now: 68 * ms), 4)
        try expect(mouse[6] == 0, "buttons not released")
        _ = m.didWrite(count: mouse.count, now: 68 * ms)
        try expect(m.phase == .closing, "closed before final ACK")
        let closed = m.receive(mouseACK, now: 69 * ms)
        try expect(closed.contains(.didFinishGracefulClose) && closed.contains(.closePort(reason: nil)) &&
                   m.phase == .disconnected, "clean close completion")
        try expect(m.timerFired(now: 500 * ms).isEmpty, "close completion repeated")

        // Losing focus and closing the window can request the same releases
        // back to back. Do not waste the close deadline repeating the pair.
        m = try ready()
        let pendingRelease = try expectWrite(m.resetInput(now: 30 * ms), 2)
        _ = m.didWrite(count: pendingRelease.count, now: 30 * ms)
        _ = m.beginGracefulClose(now: 31 * ms)
        let sharedMouse = try expectWrite(m.receive(keyACK, now: 200 * ms), 4)
        let sharedClose = try commit(&m, sharedMouse, 300 * ms)
        try expect(sharedClose.contains(.didFinishGracefulClose), "reset and close did not reuse releases")

        m = try ready()
        _ = m.enqueue(down, now: 30 * ms)
        _ = m.didWrite(count: 0, now: 30 * ms)
        let immediate = try expectWrite(m.beginGracefulClose(now: 31 * ms, timeoutNs: 999 * ms), 2)
        try expect(immediate[7] == 0, "unwritten key retained on close")
        _ = m.didWrite(count: immediate.count, now: 31 * ms)
        _ = m.beginGracefulClose(now: 111 * ms)
        try expect(!m.timerFired(now: 381 * ms - 1).contains(.didFinishGracefulClose), "early close")
        let timeout = m.receive(keyACK, now: 381 * ms)
        try expect(timeout.contains(.didFinishGracefulClose) && !m.snapshot.connected && write(timeout) == nil,
                   "deadline must win over ACK and repeated close")
        m = try ready()
        let zero = m.beginGracefulClose(now: 20 * ms, timeoutNs: 0)
        try expect(zero.contains(.didFinishGracefulClose) && write(zero) == nil, "zero timeout")
        m = SerialMachine()
        _ = m.didOpen(now: 1)
        try expect(write(m.beginGracefulClose(now: 2)) == nil && !m.snapshot.connected, "close before verification")

        m = try ready()
        let probe = try expectWrite(m.timerFired(now: 500 * ms), 1)
        _ = m.didWrite(count: probe.count, now: 500 * ms)
        _ = m.enqueue(down, now: 501 * ms)
        _ = m.receive(info(2), now: 502 * ms)
        try expect(m.snapshot.connected && m.phase == .waitingForTarget && !m.targetAttached &&
                   m.snapshot.queuedFrames == 0, "Target USB detached")
        try expect(m.enqueue(down, now: 503 * ms).isEmpty, "accepted detached input")
        try expect(write(m.timerFired(now: 1_000 * ms - 1)) == nil, "early detached probe")
        let retry = try expectWrite(m.timerFired(now: 1_000 * ms), 1)
        try commit(&m, retry, 1_000 * ms, response: info(0))
        try expect(m.phase == .waitingForTarget, "offline probe triggered input")
        let reattach = try expectWrite(m.timerFired(now: 1_500 * ms), 1)
        try commit(&m, reattach, 1_500 * ms, response: info(1, leds: 2))
        try expect(m.phase == .neutralizing && m.leds?.capsLock == true, "reenumeration")
        let reset = try drain(&m, from: 1_500 * ms).map { $0.1 }
        try expect(reset.map { $0[3] } == [2, 4] && reset[0][7] == 0 && m.phase == .ready, "reattach must neutralize")

        m = try ready()
        for index in 0..<512 { _ = m.enqueue(index.isMultiple(of: 2) ? down : up, now: 20 * ms) }
        let heavy = try drain(&m, from: 20 * ms)
        var lastProbe: UInt64 = 0
        var keyCount = 0
        for (time, bytes) in heavy {
            try expect(time - lastProbe <= 2_000 * ms, "probe starvation under load")
            if bytes[3] == 1 { lastProbe = time }
            if bytes[3] == 2 {
                try expect(bytes[7] == (keyCount.isMultiple(of: 2) ? 4 : 0), "probe reordered keyboard reports")
                keyCount += 1
            }
        }
        try expect(lastProbe > 0 && keyCount == 512, "busy-queue heartbeat")
    }

    private static func modifierAndKeyboard() throws {
        var input = InputState()
        let a = KeyboardReport(keys: [4])
        try expect(input.keyDown(keyCode: 0) == [a], "A down")
        let shifted = input.keyDown(keyCode: 24, modifiers: .leftShift)
        try expect(shifted == [KeyboardReport(modifiers: 2, keys: [4]), KeyboardReport(modifiers: 2, keys: [4, 46])],
                   "synthetic Shift prelude")
        try expect(input.physicalModifiers.isEmpty && input.syntheticModifiers == .leftShift, "modifier ownership")
        try expect(input.keyUp(keyCode: 24) == [a] && input.flagsChanged([]).isEmpty &&
                   input.syntheticModifiers.isEmpty, "sticky Shift after synthetic =")
        try expect(input.flagsChanged([], keyCode: 57) == [KeyboardReport(keys: [4, 57]), a], "Caps Lock dropped A")
        try expect(input.keyUp(keyCode: 0) == [KeyboardReport()], "A up")
        let sides: [(UInt, HIDModifiers)] = [(0x01, .leftControl), (0x02, .leftShift), (0x20, .leftOption),
                                            (0x08, .leftCommand), (0x2000, .rightControl), (0x04, .rightShift),
                                            (0x40, .rightOption), (0x10, .rightCommand)]
        for (flag, expected) in sides {
            try expect(HIDModifiers(macFlags: flag) == expected, "device modifier \(flag)")
        }
        try expect(HIDModifiers(macFlags: 0x1E207F).rawValue == 0xFF, "all eight sides")
        try expect(HIDModifiers(macFlags: 0x1E0000).rawValue == 0x0F, "synthetic left fallback")
        try expect(HIDModifiers(macFlags: 0x1E2054).rawValue == 0xF0, "generic + right side")
        for modifier: HIDModifiers in [.leftControl, .leftShift, .rightControl, .rightShift] {
            let held = KeyboardReport(modifiers: modifier.rawValue)
            try expect(input.flagsChanged(modifier) == [held], "standalone modifier")
            try expect(input.synchronizeMouseModifiers(modifier).isEmpty, "duplicate modifier before click")
            try expect(input.flagsChanged([]) == [KeyboardReport()], "standalone release")
            try expect(input.synchronizeMouseModifiers(modifier) == [held], "modified click missing keyboard prelude")
            try expect(input.synchronizeMouseModifiers([]) == [KeyboardReport()], "click modifier release")
        }
        try expect(input.flagsChanged(.leftOption).isEmpty, "bare Option leaked before local drag")
        try expect(input.synchronizeMouseModifiers(.leftOption, localOptionDrag: true).isEmpty, "Alt leaked into drag")
        _ = input.flagsChanged(.rightOption)
        try expect(input.keyDown(keyCode: 0, modifiers: .rightOption).last?.modifiers == 64, "remote Option+A")
        input.reset(heldModifiers: .leftCommand)
        try expect(input.keyDown(keyCode: 15, modifiers: .leftCommand).isEmpty, "forwarded a pre-focus chord")
        _ = input.flagsChanged([])
        for code: UInt16 in [0, 1, 2, 3, 4, 5] { _ = input.keyDown(keyCode: code) }
        let six = input.keys
        try expect(input.keyDown(keyCode: 6).isEmpty && input.overflowCount == 1 && input.keys == six, "7th key overflow")
        try expect(input.flagsChanged([], keyCode: 57).isEmpty && input.overflowCount == 2 && input.keys == six,
                   "Caps Lock 6KRO")
        try expect(input.keyUp(keyCode: 6).isEmpty, "release of rejected key")
        input.reset()
        for code: UInt16 in [14, 7, 8] { _ = input.keyDown(keyCode: code) }
        try expect(input.keyDown(keyCode: 14, isARepeat: true).isEmpty && input.duplicateKeyDownCount == 0, "OS repeat")
        try expect(input.keyDown(keyCode: 14).isEmpty && input.duplicateKeyDownCount == 1, "overlapping e in excel")
        _ = input.keyDown(keyCode: 37)
        try expect(input.keys == [8, 27, 6, 15], "duplicate changed held keys")
        input.reset()
        let extra: [UInt16: UInt8] = [64: 0x6C, 79: 0x6D, 80: 0x6E, 90: 0x6F, 110: 0x65]
        try expect(InputState.usages.count == 102 && extra.allSatisfy { InputState.usages[$0.key] == $0.value },
                   "original 97 plus five HID mappings")
        let combos: [(SpecialKeyCombo, UInt8, UInt8)] = [
            (.ctrlAltDelete, 5, 76), (.winL, 8, 15), (.altTab, 4, 43), (.printScreen, 0, 70),
            (.ctrlShiftEsc, 3, 41), (.winTab, 8, 43)
        ]
        for (combo, mask, key) in combos {
            let pressed = KeyboardReport(modifiers: mask, keys: [key])
            let held = KeyboardReport(modifiers: mask)
            let expected = mask == 0 ? [pressed, KeyboardReport()] : [held, pressed, held, KeyboardReport()]
            try expect(combo.reports == expected, "special chord \(combo)")
        }
    }

    private static func commandAndMouseOwnership() throws {
        var input = InputState()
        let neutral = KeyboardReport()
        for side: HIDModifiers in [.leftCommand, .rightCommand] {
            let win = KeyboardReport(modifiers: side.rawValue)
            for code: UInt16 in [9, 13, 12] {
                var reports = input.flagsChanged(side)
                input.discardPendingCommand()
                reports += input.keyUp(keyCode: code)
                reports += input.flagsChanged([])
                try expect(reports.isEmpty, "local Cmd+\(code) leaked Win \(reports)")
                try expect(input.flagsChanged(side).isEmpty && input.keyDown(keyCode: code, modifiers: side).isEmpty &&
                           input.flagsChanged([]).isEmpty, "local shortcut on keyDown path")
                try expect(input.flagsChanged(side).isEmpty && input.keyDown(keyCode: code).isEmpty &&
                           input.flagsChanged([]).isEmpty, "local shortcut without duplicate flags on keyDown")
                // Overlapping prior key (A down -> Command down -> A up -> Cmd+V/W/Q) must not leak Win.
                var overlap = input.keyDown(keyCode: 0)
                overlap += input.flagsChanged(side)
                overlap += input.keyUp(keyCode: 0)
                overlap += input.keyDown(keyCode: code, modifiers: side)
                overlap += input.keyUp(keyCode: code)
                overlap += input.flagsChanged([])
                try expect(overlap == [KeyboardReport(keys: [4]), neutral],
                           "overlapping local Cmd+\(code) leaked Win \(overlap)")
            }
            try expect(input.flagsChanged(side).isEmpty && input.flagsChanged([]) == [win, neutral], "solo Win tap")
            try expect(input.flagsChanged(side).isEmpty, "Win before focus loss")
            input.reset(heldModifiers: side)
            try expect(input.flagsChanged([]).isEmpty, "Win tap after reset")
            try expect(input.flagsChanged(side).isEmpty &&
                       input.keyDown(keyCode: 15, modifiers: side) == [win, KeyboardReport(modifiers: side.rawValue, keys: [21])],
                       "Win+R must start with Win")
            try expect(input.flagsChanged([]) == [neutral] && input.keys.isEmpty && input.keyUp(keyCode: 15).isEmpty,
                       "AppKit consumed R keyUp")
            try expect(input.flagsChanged(side).isEmpty && input.beginMouseGesture(windowActive: true) &&
                       input.synchronizeMouseModifiers(side) == [win], "Win+click")
            try expect(input.endMouseGesture() && input.finishMouseModifiers().isEmpty &&
                       input.flagsChanged([]) == [neutral], "Win click release")
        }
        _ = input.keyDown(keyCode: 0)
        _ = input.flagsChanged(.leftCommand)
        _ = input.keyDown(keyCode: 15, modifiers: .leftCommand)
        _ = input.flagsChanged(.command)
        _ = input.flagsChanged(.rightCommand)
        try expect(input.keys == [4, 21], "released R with another Command held")
        try expect(input.flagsChanged([]) == [KeyboardReport(keys: [4])] && input.keys == [4], "released unrelated A")
        input.reset()
        try expect(input.beginMouseGesture(windowActive: true) &&
                   input.synchronizeMouseModifiers(.leftControl) == [KeyboardReport(modifiers: 1)] &&
                   input.physicalModifiers.isEmpty, "synthetic Ctrl click became physical")
        try expect(input.endMouseGesture() && input.finishMouseModifiers() == [neutral] &&
                   input.keyDown(keyCode: 12) == [KeyboardReport(keys: [20])], "Ctrl click polluted Q")
        _ = input.keyUp(keyCode: 12)
        try expect(input.synchronizeMouseModifiers(.rightShift, wheel: true) == [KeyboardReport(modifiers: 32)] &&
                   input.finishMouseModifiers() == [neutral] && input.keyDown(keyCode: 0) == [KeyboardReport(keys: [4])],
                   "synthetic right Shift wheel polluted A")
        input.reset()
        _ = input.flagsChanged(.rightControl)
        _ = input.beginMouseGesture(windowActive: true)
        _ = input.synchronizeMouseModifiers(.leftShift)
        try expect(input.synchronizeMouseModifiers(.leftOption, wheel: true) == [KeyboardReport(modifiers: 22)] &&
                   input.finishMouseModifiers() == [KeyboardReport(modifiers: 18)], "wheel lost drag modifiers")
        try expect(input.endMouseGesture() && input.finishMouseModifiers() == [KeyboardReport(modifiers: 16)] &&
                   input.flagsChanged([]) == [neutral], "mouse release dropped physical Ctrl")
        _ = input.keyDown(keyCode: 24, modifiers: .leftShift)
        _ = input.beginMouseGesture(windowActive: true)
        _ = input.synchronizeMouseModifiers(.leftControl)
        _ = input.beginMouseGesture(button: 2, windowActive: true)
        _ = input.endMouseGesture()
        try expect(input.finishMouseModifiers().isEmpty, "released modifiers before last mouse button")
        _ = input.endMouseGesture(button: 2)
        try expect(input.finishMouseModifiers() == [KeyboardReport(modifiers: 2, keys: [46])] &&
                   input.keyUp(keyCode: 24) == [neutral], "lost synthetic keyboard modifier on mouse release")
        _ = input.beginMouseGesture(windowActive: true)
        _ = input.synchronizeMouseModifiers(.rightCommand)
        _ = input.flagsChanged(.rightCommand)
        _ = input.keyDown(keyCode: 15, modifiers: .rightCommand)
        try expect(input.flagsChanged([]) == [KeyboardReport(modifiers: 128)],
                   "lost R release when the mouse still owns the same Win modifier")
        _ = input.endMouseGesture()
        try expect(input.finishMouseModifiers() == [neutral], "shared Command final release")
        // Verify merged GET_INFO read burst [off, on] preserves the latest LED state.
        var machine = SerialMachine()
        let t0: UInt64 = 1_000_000_000
        _ = machine.didOpen(now: t0)
        _ = machine.didWrite(count: 6, now: t0)
        _ = machine.receive(info(1, leds: 0) + info(1, leds: 2), now: t0 + 1_000_000)
        try expect(machine.leds?.capsLock == true, "merged GET_INFO burst dropped latest Caps Lock LED")
    }

    private static func routingAndGestures() throws {
        let states: [InputRoutingState] = [
            .waitingForVideo, .videoOffline("video"), .keyboardOffline("serial"), .checkingKeyboard,
            .waitingForTarget, .sheetOpen, .menuOpen, .windowInactive, .canvasUnfocused, .resizeMode, .typingText,
            .pairingUnconfirmed, .forwarding
        ]
        for state in states {
            try expect(!state.statusSummary.isEmpty && state.allowsForwarding == (state == .forwarding) &&
                       state.allowsForwarding == (state.pauseReason == nil), "routing consistency \(state)")
        }
        try expect(states[1].pauseReason == "video" && states[2].pauseReason == "serial", "offline reason")
        for code in InputState.usages.keys {
            let decision: KeyEquivalentDecision = code == 9 ? .macPaste : ([12, 13].contains(code) ? .passToAppKit : .forwardToRemote)
            for side: HIDModifiers in [.leftCommand, .rightCommand] {
                try expect(InputState.keyEquivalentDecision(keyCode: code, modifiers: side) == decision, "Cmd+\(code)")
                try expect(InputState.keyEquivalentDecision(keyCode: code, modifiers: [side, .leftShift]) == .forwardToRemote,
                           "Shift+Cmd+\(code)")
            }
        }
        try expect(InputState.keyEquivalentDecision(keyCode: 200, modifiers: .leftCommand) == .passToAppKit &&
                   InputState.keyEquivalentDecision(keyCode: 9, modifiers: .leftControl) == .passToAppKit, "unmapped shortcut")
        var input = InputState()
        try expect(!input.beginMouseGesture(windowActive: false) && input.isActivationGesture, "first inactive click")
        try expect(!input.shouldForwardDrag() && !input.endMouseGesture() && !input.isActivationGesture && input.buttons == 0,
                   "activation gesture escaped")
        try expect(input.beginMouseGesture(windowActive: true) && input.shouldForwardDrag() && input.endMouseGesture(),
                   "next click swallowed")
        try expect(input.scrollWheel(deltaY: 6, isPrecise: true).isEmpty && input.wheelFraction == 0.5, "fraction")
        try expect(input.scrollWheel(deltaY: 100, isMomentum: true).isEmpty && input.wheelFraction == 0.5, "momentum")
        try expect(input.scrollWheel(deltaY: 6, isPrecise: true) == [1], "accumulation")
        try expect(input.scrollWheel(deltaY: 300, isDirectionInverted: true) == [-127, -127, -46], "negative wheel split")
        try expect(input.scrollWheel(deltaY: 128) == [127, 1], "positive split")
        try expect(input.scrollWheel(deltaY: Double(Int32.max)) == [127, 127, 127, 127] &&
                   input.scrollWheel(deltaY: Double(Int32.min)) == [-127, -127, -127, -127],
                   "one wheel event exceeded four reports")
        try expect(input.scrollWheel(deltaY: .infinity).isEmpty && input.scrollWheel(deltaY: 1) == [1],
                   "wheel overflow left a backlog")
        var drag = WindowMoveState()
        drag.begin()
        try expect(drag.moving && !drag.checkRelease(pressedButtons: 3) && drag.moving,
                   "performDrag returned with left button down")
        try expect(drag.checkRelease(pressedButtons: 2) && !drag.moving && !drag.checkRelease(pressedButtons: 0),
                   "drag ended more than once or waited for wrong button")
        drag.begin()
        drag.cancel()
        try expect(!drag.moving && !drag.checkRelease(pressedButtons: 0), "focus loss kept drag paused")
        _ = input.scrollWheel(deltaY: 0.25, isGestureEnded: true)
        try expect(input.wheelFraction == 0, "gesture end")
        _ = input.scrollWheel(deltaY: 0.5)
        _ = input.scrollWheel(deltaY: 1, isMomentum: true, isGestureEnded: true)
        try expect(input.wheelFraction == 0, "momentum end")
        _ = input.scrollWheel(deltaY: -0.5)
        input.reset()
        try expect(input.wheelFraction == 0, "focus loss")
    }

    // Decode through an independent HID -> US keyboard layout.
    private static func decode(_ report: KeyboardReport) -> Character? {
        guard report.keys.count == 1, let usage = report.keys.first,
              report.modifiers == 0 || report.modifiers == 2 else { return nil }
        let shifted = report.modifiers == 2
        if (4...29).contains(usage) {
            return Character(UnicodeScalar(usage - 4 + (shifted ? 65 : 97)))
        }
        if (30...39).contains(usage) {
            return Array(shifted ? "!@#$%^&*()" : "1234567890")[Int(usage - 30)]
        }
        let punctuation: [UInt8: String] = [
            44: "  ", 45: "-_", 46: "=+", 47: "[{", 48: "]}", 49: "\\|", 51: ";:", 52: "'\"",
            53: "\u{60}~", 54: ",<", 55: ".>", 56: "/?"
        ]
        return shifted ? punctuation[usage]?.last : punctuation[usage]?.first
    }

    private static func typing() throws {
        let ascii = String((32...126).map { Character(UnicodeScalar($0)!) })
        try expect(ascii.count == 95 && TextTyper.validate(ascii) == nil, "printable ASCII range")
        for ch in ascii {
            guard let key = TextTyper.asciiKey(for: ch) else { throw Failure(description: "missing ASCII \(ch)") }
            let report = KeyboardReport(modifiers: key.shift ? 2 : 0, keys: [key.usage])
            try expect(decode(report) == ch, "US layout \(ch)")
        }
        for invalid in ["中", "🍎", "\n", "\r", "\t", "\u{0}", "\u{7F}", "\u{1B}"] {
            let text = "ok" + invalid + "suffix"
            guard let issue = TextTyper.validate(text) else { throw Failure(description: "accepted invalid ASCII") }
            try expect(issue.position == 3 && !issue.reason.isEmpty, "invalid character location")
            try expect((try? TextTyper(text)) == nil, "invalid input partly accepted")
        }
        let caps = KeyboardLEDs(raw: 2)
        let letters = TypingLEDPolicy("a2B4")
        for confirmed in 0...4 {
            let progress = TextTypingProgress(confirmedCount: confirmed, totalCount: 4, uncertainInFlight: false)
            try expect(letters.blocked(by: caps, progress: progress) == (confirmed < 3) &&
                       !letters.blocked(by: KeyboardLEDs(raw: 0), progress: progress),
                       "Caps Lock change with \(confirmed) confirmed")
        }
        let inFlight = TextTypingProgress(confirmedCount: 2, totalCount: 4, uncertainInFlight: true)
        try expect(!letters.blocked(by: caps, progress: inFlight), "already sent letter blocked numeric suffix")
        try expect(!TypingLEDPolicy("123!").blocked(by: caps, progress: inFlight), "Caps Lock blocked punctuation")
        try expect(TextTyper.validate("1z", leds: caps)?.position == 2 &&
                   TextTyper.validate("A", leds: caps)?.reason.contains("Caps Lock") == true &&
                   TextTyper.validate("=+123!", leds: caps) == nil, "Caps Lock preflight")
        let empty = try TextTyper("")
        try expect(empty.isFinished && empty.progress.totalCount == 0, "empty string")
        let sample = String(repeating: "kvm09(abc,def);'ghi':\"jkl\"-", count: 13) + "end"
        try expect(sample.count == 354, "original fixture")
        for text in [ascii, "=+==++", "excel", "aaaa", sample] {
            var typer = try TextTyper(text)
            var m = try ready()
            var time = 20 * ms
            // A new enqueue can inherit the already armed heartbeat timer.
            var deadline: UInt64? = 500 * ms
            var decoded = ""
            var prelude = false
            var keyHeld = false
            var reports = 0
            while !typer.isFinished {
                let id = m.nextKeyboardSequence
                guard let report = typer.nextReport(sequence: id) else { throw Failure(description: "missing report") }
                try expect(typer.nextReport(sequence: id + 1) == nil && !typer.acknowledge(sequence: id + 1),
                           "advanced without matching ACK")
                let previous = typer.progress
                if report.keys.isEmpty && report.modifiers == 2 {
                    try expect(!prelude && !keyHeld, "duplicate shift prelude")
                    prelude = true
                } else if let ch = decode(report) {
                    try expect(!keyHeld && prelude == (report.modifiers == 2), "missed Shift or key-up")
                    decoded.append(ch)
                    prelude = false
                    keyHeld = true
                } else {
                    try expect(keyHeld && report == KeyboardReport(), "invalid up sequence")
                    keyHeld = false
                }
                var beforeWrite = typer
                try expect(beforeWrite.cancel() == previous && beforeWrite.nextReport(sequence: id + 1) == nil,
                           "cancel before write")
                var actions = m.enqueue(.keyboard(report), now: time)
                var acknowledged = false
                for _ in 0..<8 {
                    deadline = timer(actions) ?? deadline
                    if let bytes = write(actions) {
                        if bytes[3] == 2 {
                            try expect(bytes == SerialCodec.encodeKeyboard(report), "serial text changed report")
                            typer.didStartWriting(sequence: id)
                            var partial = typer
                            let cancelled = partial.cancel()
                            try expect(cancelled.confirmedCount == previous.confirmedCount &&
                                       cancelled.uncertainInFlight == (keyHeld || previous.uncertainInFlight) &&
                                       !partial.acknowledge(sequence: id), "cancel during transmission")
                        } else {
                            try expect(bytes[3] == 1, "spurious frame during text")
                        }
                        actions = try commit(&m, bytes, time)
                        if actions.contains(.didAcknowledgeKeyboard(sequence: id)) {
                            deadline = timer(actions) ?? deadline
                            acknowledged = typer.acknowledge(sequence: id)
                            break
                        }
                    } else if let due = deadline, due > time {
                        time = due
                        deadline = nil
                        actions = m.timerFired(now: time)
                    } else {
                        throw Failure(description: "typing stalled \(actions)")
                    }
                }
                try expect(acknowledged && !typer.acknowledge(sequence: id), "wrong keyboard sequence")
                let progress = typer.progress
                try expect(progress.confirmedCount == decoded.count - (keyHeld ? 1 : 0) &&
                           progress.totalCount == text.count && progress.uncertainInFlight == keyHeld, "confirmation count")
                var stopped = typer
                try expect(stopped.cancel() == progress && stopped.nextReport(sequence: id + 1) == nil,
                           "cancel after ACK")
                reports += 1
                try expect(reports <= 3 * text.count, "typing failed to terminate")
            }
            try expect(decoded == text && typer.progress.confirmedCount == text.count &&
                       !typer.progress.uncertainInFlight && typer.nextReport(sequence: 0) == nil, "ASCII round trip")
        }
    }
}
