import AppKit
import Darwin

@main struct InputChecks {
    static func run(_ duration: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(duration))
    }

    static func bytes(from master: Int32) -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: 2048)
        let count = buffer.withUnsafeMutableBytes { read(master, $0.baseAddress!, $0.count) }
        return Array(buffer.prefix(max(0, count)))
    }

    final class Peer {
        private(set) var master: Int32
        private var timer: Timer?
        private var buffer: [UInt8] = []
        private(set) var packets: [[UInt8]] = []
        private(set) var receivedAt: [TimeInterval] = []
        var respond = true
        var attached = true
        var errorCode: UInt8 = 0

        init(_ serial: KVMSerial) {
            var master: Int32 = -1, slave: Int32 = -1
            precondition(openpty(&master, &slave, nil, nil, nil) == 0)
            self.master = master
            precondition(fcntl(master, F_SETFL, O_NONBLOCK) == 0)
            serial.openPort(String(cString: ttyname(slave)))
            close(slave)
            precondition(serial.connected && !serial.ready)
            let timer = Timer(timeInterval: 0.002, repeats: true) { [weak self] _ in self?.receive() }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }

        private func receive() {
            buffer.append(contentsOf: InputChecks.bytes(from: master))
            while buffer.count >= 6 {
                precondition(buffer[0...1].elementsEqual([0x57, 0xab]))
                let length = Int(buffer[4]) + 6
                guard buffer.count >= length else { return }
                let packet = Array(buffer.prefix(length))
                buffer.removeFirst(length)
                precondition(packet.dropLast().reduce(0, &+) == packet.last)
                packets.append(packet)
                receivedAt.append(ProcessInfo.processInfo.systemUptime)
                if respond { reply(to: packet[3]) }
            }
        }

        func reply(to command: UInt8) {
            let data: [UInt8] = command == 1 ? [0x30, attached ? 1 : 0, 0, 0, 0, 0, 0, 0] : [errorCode]
            var response: [UInt8] = [0x57, 0xab, 0, 0x80 | command, UInt8(data.count)] + data
            response.append(response.reduce(0, &+))
            if command == 1 {
                precondition(write(master, response, 5) == 5)
                let payload = Array(response.dropFirst(5))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [self] in
                    precondition(write(master, payload, payload.count) == payload.count)
                }
            } else {
                precondition(write(master, response, response.count) == response.count)
            }
        }

        func take() -> [[UInt8]] {
            defer { packets.removeAll(); receivedAt.removeAll() }
            return packets
        }

        func unplug() {
            timer?.invalidate()
            close(master)
        }
    }

    static func main() throws {
        let serial = KVMSerial()
        var notifications = 0
        serial.onChange = { notifications += 1 }
        let peer = Peer(serial)
        run(0.1)
        precondition(peer.take().map { $0[3] } == [2, 4, 1])
        precondition(serial.ready && notifications == 1)

        peer.respond = false
        serial.keyboard(8, [21])
        serial.keyboard(0, [])
        run(0.12)
        precondition(peer.packets.count == 1 && peer.packets[0][5] == 8 && peer.packets[0][7] == 21, "\(peer.packets) \(serial.error)")
        peer.reply(to: 2)
        peer.respond = true
        run(0.06)
        precondition(peer.take().filter { $0[3] == 2 }.count == 2)

        serial.keyboard(0, [4])
        serial.keyboard(0, [4, 5])
        serial.keyboard(0, [])
        run(0.1)
        let keyboardTimes = zip(peer.packets, peer.receivedAt).filter { $0.0[3] == 2 }.map { $0.1 }
        precondition(keyboardTimes.count == 3)
        precondition(keyboardTimes[1] - keyboardTimes[0] >= 0.020)
        precondition(keyboardTimes[2] - keyboardTimes[1] >= 0.020)
        _ = peer.take()

        let sample = String(repeating: "kvm09(abc,def);'ghi':\"jkl\"-", count: 13) + "end"
        let symbols: [Character: (UInt8, UInt8)] = ["0":(0,39),"9":(0,38),"(":(2,38),")":(2,39),
            ",":(0,54),";":(0,51),"'":(0,52),":":(2,51),"\"":(2,52),"-":(0,45)]
        func usage(_ ch: Character) -> (UInt8, UInt8) {
            symbols[ch] ?? (0, UInt8(ch.asciiValue! - 97 + 4))
        }
        precondition(sample.count == 354)
        for duration in [0.030, 0.065] {
            for ch in sample {
                let (flags, key) = usage(ch)
                if flags != 0 { serial.keyboard(flags, []) }
                serial.keyboard(flags, [key])
                run(duration)
                serial.keyboard(0, [])
            }
            // A continuous 30 ms source can finish before its paced reports drain.
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while serial.ready && ProcessInfo.processInfo.systemUptime < deadline {
                let keyboard = peer.packets.filter { $0[3] == 2 }
                if keyboard.filter({ $0[7] != 0 }).count >= sample.count,
                   keyboard.last?[5..<13].allSatisfy({ $0 == 0 }) == true { break }
                run(0.05)
            }
            let report = peer.take().filter { $0[3] == 2 }
            let pressed = report.filter { $0[7] != 0 }
            precondition(serial.ready && pressed.count == sample.count, "\(duration): \(pressed.count)/\(sample.count) \(serial.error)")
            for (packet, ch) in zip(pressed, sample) {
                let (flags, key) = usage(ch)
                precondition(packet[5] == flags && packet[7] == key)
            }
            precondition(report.last?[5..<13].allSatisfy { $0 == 0 } == true)
        }
        serial.mouse(CGPoint(x: 0.1, y: 0.1), buttons: 0, motion: true)
        serial.mouse(CGPoint(x: 0.2, y: 0.2), buttons: 0, motion: true)
        serial.mouse(CGPoint(x: 0.2, y: 0.2), buttons: 1)
        serial.mouse(CGPoint(x: 0.2, y: 0.2), buttons: 0)
        run(0.16)
        precondition(peer.take().filter { $0[3] == 4 }.map { $0[6] } == [0, 1, 0])

        serial.keyboard(8, [32])
        serial.keyboard(0, [32])
        serial.resetInput()
        run(0.1)
        precondition(peer.take().filter { $0[3] == 2 }.allSatisfy { $0[5..<13].allSatisfy { $0 == 0 } })
        peer.attached = false
        run(0.65)
        precondition(notifications == 2 && !serial.connected && serial.error.contains("未完成"))
        peer.unplug()

        let reconnected = Peer(serial)
        run(0.1)
        precondition(reconnected.take().map { $0[3] } == [2, 4, 1])
        serial.mouse(CGPoint(x: 0.5, y: 0.5), buttons: 1)
        serial.mouse(CGPoint(x: 0.5, y: 0.5), buttons: 0)
        run(0.1)
        let afterReconnect = reconnected.take()
        precondition(!afterReconnect.contains { $0[3] == 2 })
        precondition(afterReconnect.filter { $0[3] == 4 }.map { $0[6] } == [1, 0])
        reconnected.errorCode = 1
        serial.keyboard(0, [14])
        serial.keyboard(0, [25])
        run(0.1)
        precondition(!serial.connected && notifications == 4 && serial.error.contains("未完成"))
        precondition(reconnected.take().filter { $0[3] == 2 }.map { $0[7] } == [14])
        reconnected.unplug()

        let noReply = Peer(serial)
        run(0.1)
        _ = noReply.take()
        noReply.respond = false
        serial.keyboard(0, [14])
        serial.keyboard(0, [25])
        run(0.65)
        precondition(!serial.connected && notifications == 6 && serial.error.contains("未确认"))
        precondition(noReply.take().filter { $0[3] == 2 }.map { $0[7] } == [14])
        noReply.unplug()

        let removedPort = Peer(serial)
        run(0.1)
        precondition(serial.ready)
        removedPort.unplug()
        run(0.1)
        precondition(!serial.connected && notifications == 8)

        let aspect: CGFloat = 16/9
        for scale: CGFloat in [0.7, 1, 1.6] {
            let bounds = CGRect(x: 0, y: 0, width: 960 * scale, height: 600 * scale)
            let button = CGPoint(x: bounds.width * 0.86, y: bounds.midY - 54 * scale)
            let mapped = videoPosition(button, in: bounds, aspect: aspect)!
            precondition(abs(mapped.x - 0.86) < 0.00001 && abs(mapped.y - 0.6) < 0.00001)
        }
        precondition(videoPosition(.zero, in: .zero, aspect: aspect) == nil)
        let bounds = CGRect(x: 0, y: 0, width: 960, height: 540)
        let anchor = CGPoint(x: 0.4, y: 0.6)
        let magnified = videoViewport(in: bounds, magnifiedAt: anchor)
        let button = CGPoint(x: 480, y: 324)
        let shown = CGPoint(x: 576, y: 324)
        precondition(bounds.contains(shown))
        precondition(videoPosition(button, in: bounds, aspect: aspect) ==
                     videoPosition(shown, in: magnified, aspect: aspect))
        let unicode = "  中文，测试。\n  第二行：结束！"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try USBBatch.writeClipboardText(unicode, in: directory)
        let disk = directory.appendingPathComponent("test-volume", isDirectory: true)
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: false)
        let batch = try USBBatch.copy([file], to: disk, device: -1, validate: {})
        let stored = try Data(contentsOf: batch.appendingPathComponent(file.lastPathComponent))
        precondition(stored == Data(unicode.utf8))
        print("Input checks passed: acknowledged input, ordering, 354-character fixtures, cancellation, recovery, coordinates, and exact UTF-8.")

    }
}
