import AppKit
import Darwin
import IOKit
import IOKit.serial

/// Use only the configured CH340 callout. Never substitute another USB serial adapter.
final class KVMSerial {
    private var fd: Int32 = -1
    private(set) var error = ""
    var connected: Bool { fd >= 0 }
    private(set) var ready = false
    var onChange: (() -> Void)?
    private var saved = termios()
    private var timer: Timer?
    private var frames: [(bytes: [UInt8], motion: Bool)] = []
    private var offset = 0
    private var lastWrite: TimeInterval = 0
    private var lastReport: TimeInterval = 0
    private var keyboardReadyAt: TimeInterval = 0
    private var reportedKeys: ArraySlice<UInt8> = []
    private var nextProbe: TimeInterval = 0
    private var pendingReply: (command: UInt8, deadline: TimeInterval)?
    private var replies: [UInt8] = []
    private var pointer = CGPoint(x: 0.5, y: 0.5)
    private let pathKey = "KVMSerialPath"
    var selectedPath: String? { UserDefaults.standard.string(forKey:pathKey) }

    func available() -> [String] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOSerialBSDServiceValue), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var result: [String] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            func prop(_ key: String) -> Any? {
                IORegistryEntrySearchCFProperty(entry, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                     IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
            }
            if (prop("idVendor") as? NSNumber)?.intValue == 0x1a86,
               (prop("idProduct") as? NSNumber)?.intValue == 0x7523,
               let path = prop(kIOCalloutDeviceKey) as? String { result.append(path) }
        }
        return result.sorted()
    }
    func select(_ path: String) { closePort(); UserDefaults.standard.set(path, forKey:pathKey); connect() }
    func connect() {
        defer { onChange?() }
        guard !connected else { return }
        guard let path = selectedPath, available().contains(path) else { error = "请从「控制」菜单选择 NanoKVM 的 USB 串口。"; return }
        openPort(path)
    }

    func openPort(_ path: String) {
        let port = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard port >= 0 else { error = "无法打开串口，请关闭浏览器里的 NanoKVM 控制页，然后重连。"; return }
        var config = termios()
        guard ioctl(port, TIOCEXCL) == 0, tcgetattr(port,&config) == 0 else {
            Darwin.close(port); error = "无法独占串口，请关闭其他 NanoKVM 控制窗口。"; return
        }
        saved = config
        cfmakeraw(&config)
        config.c_cflag |= tcflag_t(CLOCAL | CREAD)
        cfsetspeed(&config, speed_t(B57600))
        guard tcsetattr(port,TCSANOW,&config) == 0 else { Darwin.close(port); error = "无法配置 NanoKVM 串口。"; return }
        fd = port; error = ""
        tcflush(port, TCIOFLUSH)
        lastReport = 0
        keyboardReadyAt = 0
        reportedKeys = []
        nextProbe = 0
        resetInput()
        let service = Timer(timeInterval: 0.004, repeats: true) { [weak self] _ in self?.service() }
        RunLoop.main.add(service, forMode: .common)
        timer = service
    }

    func closePort() {
        timer?.invalidate()
        timer = nil
        frames.removeAll()
        offset = 0
        pendingReply = nil
        ready = false
        replies.removeAll()
        guard fd >= 0 else { return }
        tcflush(fd, TCIOFLUSH)
        tcsetattr(fd, TCSANOW, &saved)
        Darwin.close(fd)
        fd = -1
    }

    private func fail(_ message: String) {
        closePort()
        error = message
        onChange?()
    }

    func resetInput() {
        guard connected else { return }
        // A started packet must finish so the chip can parse the release packets.
        frames = offset > 0 ? Array(frames.prefix(1)) : []
        keyboard(0, [])
        mouse(pointer, buttons: 0)
    }

    private func service() {
        guard connected else { return }
        var port = pollfd(fd: fd, events: Int16(POLLIN | POLLOUT), revents: 0)
        let result = poll(&port, 1, 0)
        if result < 0 && errno == EINTR { return }
        if result < 0 || port.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 {
            fail("键鼠串口已断开。请重连并检查输入是否完整。")
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if port.revents & Int16(POLLIN) != 0 { readReplies() }
        guard connected else { return }
        if let pendingReply {
            if now > pendingReply.deadline {
                fail("键鼠设备未确认输入，输入可能未完成。请检查连接后重连。")
            }
            return
        }
        if now >= nextProbe && frames.count < 16 &&
            !frames.contains(where: { $0.bytes[3] == 1 }) {
            send(1, [])
            nextProbe = now + 0.5
        }
        guard let frame = frames.first else { return }
        guard now - lastWrite < 0.5 else {
            fail("键鼠发送超时，输入可能未完成。请检查后重连。")
            return
        }
        guard port.revents & Int16(POLLOUT) != 0,
              offset != 0 || (now - lastReport >= 0.010 &&
                              (frame.bytes[3] != 2 || now >= keyboardReadyAt)) else { return }
        let count = frame.bytes.withUnsafeBytes {
            Darwin.write(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset)
        }
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard count > 0 else {
            fail("键鼠传输中断，输入可能未完成。请检查后重连。")
            return
        }
        lastWrite = now
        offset += count
        if offset == frame.bytes.count {
            frames.removeFirst()
            offset = 0
            lastReport = now
            pendingReply = (frame.bytes[3], now + 0.5)
            if frame.bytes[3] == 2 {
                let down = frame.bytes[7..<13]
                // A serial acknowledgment can arrive before Windows polls the new key state.
                if down.contains(where: { $0 != 0 && !reportedKeys.contains($0) }) {
                    keyboardReadyAt = now + 0.024
                }
                reportedKeys = down
            }
        }
    }

    private func readReplies() {
        var buffer = [UInt8](repeating: 0, count: 256)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
        guard count > 0 else { return }
        replies.append(contentsOf: buffer.prefix(count))
        while replies.count >= 6 {
            guard replies[0] == 0x57, replies[1] == 0xab, replies[2] == 0 else {
                replies.removeFirst()
                continue
            }
            let length = Int(replies[4]) + 6
            guard replies.count >= length else { return }
            let packet = replies.prefix(length)
            guard packet.dropLast().reduce(0, &+) == packet.last else {
                replies.removeFirst()
                continue
            }
            replies.removeFirst(length)
            guard let pending = pendingReply, packet[3] & 0x3f == pending.command else { continue }
            guard packet[3] == (pending.command | 0x80),
                  pending.command == 1 ? length == 14 && packet[5] >= 0x30 : length == 7 && packet[5] == 0 else {
                fail("键鼠设备返回发送错误，输入可能未完成。请检查连接后重连。")
                return
            }
            pendingReply = nil
            if pending.command == 1 {
                if packet[6] == 0 {
                    fail("未检测到被控机的 USB 键鼠连接，输入可能未完成。请检查 Target USB 后重连。")
                    return
                }
                if !ready {
                    ready = true
                    onChange?()
                }
            }
        }
    }

    private func send(_ command: UInt8, _ data: [UInt8], motion: Bool = false) {
        guard connected else { return }
        var frame: [UInt8] = [0x57, 0xab, 0, command, UInt8(data.count)] + data
        frame.append(frame.reduce(0, &+))
        if motion && frames.last?.motion == true && (frames.count > 1 || offset == 0) {
            frames[frames.count - 1] = (frame, true)
            return
        }
        guard frames.count < 256 else {
            fail("键鼠输入积压，输入可能未完成。请检查后重连。")
            return
        }
        if frames.isEmpty { lastWrite = ProcessInfo.processInfo.systemUptime }
        frames.append((frame, motion))
    }
    func keyboard(_ modifiers: UInt8,_ keys: [UInt8]) {
        let down = Array(keys.prefix(6))
        send(2,[modifiers,0] + down + Array(repeating:0,count:6-down.count))
    }
    func mouse(_ point: CGPoint, buttons: UInt8, wheel: Int = 0, motion: Bool = false) {
        pointer = point
        func coord(_ v: CGFloat) -> [UInt8] {
            let n = Int((min(1,max(0,v)) * 4095).rounded())
            return [UInt8(n & 255),UInt8(n >> 8)]
        }
        send(4,[2,buttons]+coord(point.x)+coord(point.y)+[UInt8(bitPattern:Int8(clamping:wheel))], motion: motion)
    }
}
