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

    static func packets(_ bytes: [UInt8]) -> [[UInt8]] {
        var index = 0
        var packets: [[UInt8]] = []
        while index < bytes.count {
            precondition(bytes.count - index >= 6 && bytes[index...index + 1].elementsEqual([0x57, 0xab]))
            let end = index + 6 + Int(bytes[index + 4])
            precondition(end <= bytes.count && bytes[index..<end - 1].reduce(0, &+) == bytes[end - 1])
            packets.append(Array(bytes[index..<end]))
            index = end
        }
        return packets
    }

    static func pty(_ serial: KVMSerial) -> Int32 {
        var master: Int32 = -1, slave: Int32 = -1
        precondition(openpty(&master, &slave, nil, nil, nil) == 0)
        precondition(fcntl(master, F_SETFL, O_NONBLOCK) == 0)
        serial.openPort(String(cString: ttyname(slave)))
        close(slave)
        precondition(serial.connected && !serial.ready)
        run(0.1)
        let initial = packets(bytes(from: master))
        precondition(initial.map { $0[3] } == [2, 4, 1])
        precondition(initial[0][5..<13].allSatisfy { $0 == 0 } && initial[1][6] == 0)
        return master
    }

    static func reply(to master: Int32, attached: Bool) {
        var response: [UInt8] = [0x57, 0xab, 0, 0x81, 8, 0x30, attached ? 1 : 0, 0, 0, 0, 0, 0, 0]
        response.append(response.reduce(0, &+))
        precondition(write(master, response, 5) == 5)
        run(0.02)
        precondition(write(master, Array(response.dropFirst(5)), response.count - 5) == response.count - 5)
        run(0.03)
    }

    static func main() {
        let serial = KVMSerial()
        var notifications = 0
        serial.onChange = { notifications += 1 }
        let master = pty(serial)
        reply(to: master, attached: true)
        precondition(serial.ready && notifications == 1)
        let shiftedAndPlain: [(UInt8, UInt8)] = [(2, 38), (0, 54), (0, 51), (2, 52), (2, 39), (2, 51)]
        for (modifier, key) in shiftedAndPlain {
            serial.keyboard(modifier, [key])
            serial.keyboard(0, [])
        }
        serial.mouse(CGPoint(x: 0.1, y: 0.1), buttons: 0, motion: true)
        serial.mouse(CGPoint(x: 0.2, y: 0.2), buttons: 0, motion: true)
        serial.mouse(CGPoint(x: 0.2, y: 0.2), buttons: 1)
        serial.mouse(CGPoint(x: 0.2, y: 0.2), buttons: 0)
        run(0.32)
        let sent = packets(bytes(from: master))
        let keyFrames = sent.filter { $0[3] == 2 }
        precondition(keyFrames.count == shiftedAndPlain.count * 2)
        for (i, (modifier, key)) in shiftedAndPlain.enumerated() {
            precondition(keyFrames[2*i][5] == modifier && keyFrames[2*i][7] == key)
            precondition(keyFrames[2*i+1][5..<13].allSatisfy { $0 == 0 })
        }
        precondition(sent.filter { $0[3] == 4 }.map { $0[6] } == [0, 1, 0])
        serial.keyboard(8, [32])
        serial.keyboard(0, [32])
        serial.resetInput()
        run(0.1)
        precondition(packets(bytes(from: master)).filter { $0[3] == 2 }.allSatisfy { $0[5..<13].allSatisfy { $0 == 0 } })
        serial.keyboard(0, [4])
        reply(to: master, attached: false)
        precondition(notifications == 2 && !serial.connected && serial.error.contains("未完成"))
        close(master)

        let reconnected = pty(serial)
        reply(to: reconnected, attached: true)
        serial.mouse(CGPoint(x: 0.5, y: 0.5), buttons: 1)
        serial.mouse(CGPoint(x: 0.5, y: 0.5), buttons: 0)
        run(0.1)
        let afterReconnect = packets(bytes(from: reconnected))
        precondition(!afterReconnect.contains { $0[3] == 2 })
        precondition(afterReconnect.filter { $0[3] == 4 }.map { $0[6] } == [1, 0])
        close(reconnected)
        run(0.1)
        precondition(!serial.connected && notifications == 4)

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
        print("Input checks passed: framing, ordering, coalescing, cancellation, disconnection, reconnect and scaled coordinates.")
    }
}
