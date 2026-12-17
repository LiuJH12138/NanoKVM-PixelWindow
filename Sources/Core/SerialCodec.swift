struct KeyboardLEDs: Equatable {
    let numLock: Bool
    let capsLock: Bool
    let scrollLock: Bool

    init(raw: UInt8) {
        numLock = raw & 1 != 0
        capsLock = raw & 2 != 0
        scrollLock = raw & 4 != 0
    }
}

struct KeyboardReport: Equatable {
    let modifiers: UInt8
    let keys: [UInt8]

    init(modifiers: UInt8 = 0, keys: [UInt8] = []) {
        self.modifiers = modifiers
        self.keys = Array(keys.prefix(6))
    }
}

struct AbsoluteMouseReport: Equatable {
    let x: UInt16
    let y: UInt16
    let buttons: UInt8
    let wheel: Int8

    init(x: UInt16, y: UInt16, buttons: UInt8 = 0) {
        self.init(x: x, y: y, buttons: buttons, wheel: 0)
    }

    init(x: UInt16, y: UInt16, buttons: UInt8 = 0, wheel: some BinaryInteger) {
        self.x = min(x, 4095)
        self.y = min(y, 4095)
        self.buttons = buttons & 0x07
        self.wheel = Self.wheelStep(Int(clamping: wheel))
    }

    var released: Self { Self(x: x, y: y) }

    static func wheelStep(_ delta: Int) -> Int8 {
        max(-127, Int8(clamping: delta))
    }
}

enum SerialCodec {
    static let getInfo: UInt8 = 0x01
    static let keyboard: UInt8 = 0x02
    static let absoluteMouse: UInt8 = 0x04

    private static func packet(_ command: UInt8, _ data: [UInt8]) -> [UInt8] {
        var bytes: [UInt8] = [0x57, 0xAB, 0, command, UInt8(data.count)]
        bytes += data
        bytes.append(bytes.reduce(0, &+))
        return bytes
    }

    static func encodeGetInfo() -> [UInt8] { packet(getInfo, []) }

    static func encodeKeyboard(_ report: KeyboardReport) -> [UInt8] {
        var data: [UInt8] = [report.modifiers, 0]
        data += report.keys
        data += repeatElement(0, count: 6 - report.keys.count)
        return packet(keyboard, data)
    }

    static func encodeMouse(_ report: AbsoluteMouseReport) -> [UInt8] {
        packet(absoluteMouse, [
            2, report.buttons,
            UInt8(truncatingIfNeeded: report.x), UInt8(report.x >> 8),
            UInt8(truncatingIfNeeded: report.y), UInt8(report.y >> 8),
            UInt8(bitPattern: report.wheel)
        ])
    }
}

enum SerialReply: Equatable {
    case info(targetAttached: Bool, leds: KeyboardLEDs)
    case ack(command: UInt8)
    case error(command: UInt8, code: UInt8)

    var command: UInt8 {
        switch self {
        case .info: return SerialCodec.getInfo
        case .ack(let command), .error(let command, _): return command
        }
    }
}

/// The buffer contains at most one candidate packet (14 bytes). Reject an
/// impossible prefix immediately, even if the sender advertised 255 bytes.
struct SerialReplyParser {
    private var buffer: [UInt8] = []

    mutating func discardBuffer() { buffer.removeAll(keepingCapacity: true) }

    mutating func append<S: Sequence>(_ bytes: S) -> [SerialReply] where S.Element == UInt8 {
        var result: [SerialReply] = []
        for byte in bytes {
            buffer.append(byte)
            while !buffer.isEmpty {
                guard buffer[0] == 0x57,
                      buffer.count < 2 || buffer[1] == 0xAB,
                      buffer.count < 3 || buffer[2] == 0 else {
                    buffer.removeFirst()
                    continue
                }
                guard buffer.count >= 4 else { break }
                let command = buffer[3] & 0x3F
                let direction = buffer[3] & 0xC0
                guard direction == 0x80 || direction == 0xC0,
                      command == SerialCodec.getInfo || command == SerialCodec.keyboard ||
                      command == SerialCodec.absoluteMouse else {
                    buffer.removeFirst()
                    continue
                }
                guard buffer.count >= 5 else { break }
                let isInfo = direction == 0x80 && command == SerialCodec.getInfo
                let length = Int(buffer[4])
                guard length <= 64, length == (isInfo ? 8 : 1) else {
                    buffer.removeFirst()
                    continue
                }
                let size = length + 6
                guard buffer.count >= size else { break }
                let packet = buffer.prefix(size)
                guard packet.dropLast().reduce(0, &+) == packet.last else {
                    buffer.removeFirst()
                    continue
                }
                buffer.removeFirst(size)
                if isInfo {
                    guard packet[5] >= 0x30 else { continue }
                    result.append(.info(targetAttached: packet[6] == 1, leds: KeyboardLEDs(raw: packet[7])))
                } else if direction == 0xC0 || packet[5] != 0 {
                    result.append(.error(command: command, code: packet[5]))
                } else {
                    result.append(.ack(command: command))
                }
            }
        }
        return result
    }
}
