import Foundation

struct TextTypingProgress: Equatable {
    let confirmedCount: Int
    let totalCount: Int
    let uncertainInFlight: Bool
}

enum TextTypingResult: Equatable {
    case completed(TextTypingProgress)
    case cancelled(TextTypingProgress)
    case failed(TextTypingProgress, String)

    var progress: TextTypingProgress {
        switch self {
        case .completed(let progress), .cancelled(let progress), .failed(let progress, _):
            return progress
        }
    }
}

struct TextTypingIssue: LocalizedError, Equatable {
    /// One-based position. Avoid echoing the user's text in diagnostics.
    let position: Int
    let reason: String
    var errorDescription: String? { "第 \(position) 个字符\(reason)" }
}

struct TextSummary: Equatable {
    let characterCount: Int
    let lineCount: Int
    let enterCount: Int
    let tabCount: Int
    let normalizedByteCount: Int
    let isSingleLineASCII: Bool
    let isMultilineASCII: Bool
    let containsNonASCII: Bool
}

/// Pull one report at a time. No new report is available until the matching
/// sequence is acknowledged. Only an acknowledged key-up confirms a character.
struct TextTyper {
    private typealias Key = (shift: Bool, usage: UInt8)
    private static let ascii: [UInt8: Key] = {
        let rows: [(String, String, UInt8)] = [
            ("abcdefghijklmnopqrstuvwxyz", "ABCDEFGHIJKLMNOPQRSTUVWXYZ", 4),
            ("1234567890", "!@#$%^&*()", 30),
            ("-=[]\\", "_+{}|", 45),
            (";'\u{60},./", ":\"~<>?", 51)
        ]
        var table: [UInt8: Key] = [
            9: (false, 43),   // Tab
            10: (false, 40),  // Enter / Return
            32: (false, 44)   // Space
        ]
        for (plain, shifted, base) in rows {
            for (index, pair) in zip(plain.utf8, shifted.utf8).enumerated() {
                let usage = base + UInt8(index)
                table[pair.0] = (false, usage)
                table[pair.1] = (true, usage)
            }
        }
        return table
    }()

    static func asciiKey(for character: Character) -> (shift: Bool, usage: UInt8)? {
        guard let byte = character.asciiValue, (32...126).contains(byte) else { return nil }
        return ascii[byte]
    }

    static func summarize(_ text: String) -> TextSummary {
        let scalars = text.unicodeScalars
        var enterCount = 0
        var tabCount = 0
        var hasNonASCII = false
        var hasUnsupportedControl = false
        var normalizedCount = 0
        var lines = text.isEmpty ? 0 : 1
        var prevCR = false
        for scalar in scalars {
            switch scalar.value {
            case 9:
                tabCount += 1
                normalizedCount += 1
                prevCR = false
            case 10:
                if !prevCR {
                    enterCount += 1
                    lines += 1
                    normalizedCount += 1
                }
                prevCR = false
            case 13:
                enterCount += 1
                lines += 1
                normalizedCount += 1
                prevCR = true
            case 32...126:
                normalizedCount += 1
                prevCR = false
            case 0...31, 127:
                hasUnsupportedControl = true
                normalizedCount += 1
                prevCR = false
            default:
                hasNonASCII = true
                normalizedCount += 1
                prevCR = false
            }
        }
        let multilineOK = !hasNonASCII && !hasUnsupportedControl
        let singleLineOK = multilineOK && enterCount == 0 && tabCount == 0
        return TextSummary(characterCount: text.count, lineCount: lines,
                           enterCount: enterCount, tabCount: tabCount,
                           normalizedByteCount: normalizedCount,
                           isSingleLineASCII: singleLineOK, isMultilineASCII: multilineOK,
                           containsNonASCII: hasNonASCII)
    }

    static func validate(_ text: String, leds: KeyboardLEDs? = nil, allowMultiline: Bool = false) -> TextTypingIssue? {
        var firstLetter: Int?
        for (index, scalar) in text.unicodeScalars.enumerated() {
            let position = index + 1
            switch scalar.value {
            case 9:
                if !allowMultiline { return TextTypingIssue(position: position, reason: "是制表符，无法直接键入。") }
            case 10, 13:
                if !allowMultiline { return TextTypingIssue(position: position, reason: "是换行符，无法直接键入。") }
            case 65...90, 97...122:
                if firstLetter == nil { firstLetter = position }
            case 32...126: break
            case 0...31, 127:
                return TextTypingIssue(position: position, reason: "是控制字符，无法直接键入。")
            default:
                return TextTypingIssue(position: position, reason: "超出可打印 ASCII 范围。")
            }
        }
        if leds?.capsLock == true, let firstLetter {
            return TextTypingIssue(position: firstLetter, reason: "是字母，请先关闭被控机的 Caps Lock。")
        }
        return nil
    }

    private static func normalizedBytes(_ text: String, allowMultiline: Bool) -> [UInt8] {
        guard allowMultiline else { return Array(text.utf8) }
        var result: [UInt8] = []
        result.reserveCapacity(text.utf8.count)
        var afterCR = false
        for byte in text.utf8 {
            if byte == 13 {
                result.append(10)
                afterCR = true
            } else if byte == 10 {
                if !afterCR { result.append(10) }
                afterCR = false
            } else {
                result.append(byte)
                afterCR = false
            }
        }
        return result
    }

    private enum Stage { case shift, down, up }
    private let bytes: [UInt8]
    private var stage: Stage
    private var confirmed = 0
    private var uncertain = false
    private(set) var pendingSequence: UInt64?
    private(set) var isCancelled = false

    init(_ text: String, leds: KeyboardLEDs? = nil, allowMultiline: Bool = false) throws {
        if let issue = Self.validate(text, leds: leds, allowMultiline: allowMultiline) { throw issue }
        bytes = Self.normalizedBytes(text, allowMultiline: allowMultiline)
        stage = bytes.first.flatMap { Self.ascii[$0] }?.shift == true ? .shift : .down
    }

    var isFinished: Bool { confirmed == bytes.count }
    var lastLetterPosition: Int {
        guard let index = bytes.lastIndex(where: { (65...90).contains($0) || (97...122).contains($0) }) else {
            return 0
        }
        return index + 1
    }
    var progress: TextTypingProgress {
        TextTypingProgress(confirmedCount: confirmed, totalCount: bytes.count, uncertainInFlight: uncertain)
    }

    mutating func nextReport(sequence: UInt64) -> KeyboardReport? {
        guard !isFinished, !isCancelled, pendingSequence == nil,
              let key = Self.ascii[bytes[confirmed]] else { return nil }
        pendingSequence = sequence
        switch stage {
        case .shift: return KeyboardReport(modifiers: HIDModifiers.leftShift.rawValue)
        case .down: return KeyboardReport(modifiers: key.shift ? HIDModifiers.leftShift.rawValue : 0, keys: [key.usage])
        case .up: return KeyboardReport()
        }
    }

    /// A cancelled, untouched queue item is safe. Even a partial key-down
    /// has to finish on the wire before the release barrier and is uncertain.
    mutating func didStartWriting(sequence: UInt64) {
        if pendingSequence == sequence && stage == .down { uncertain = true }
    }

    @discardableResult
    mutating func acknowledge(sequence: UInt64) -> Bool {
        guard pendingSequence == sequence, !isCancelled else { return false }
        pendingSequence = nil
        switch stage {
        case .shift:
            stage = .down
        case .down:
            uncertain = true
            stage = .up
        case .up:
            uncertain = false
            confirmed += 1
            if !isFinished {
                stage = Self.ascii[bytes[confirmed]]?.shift == true ? .shift : .down
            }
        }
        return true
    }

    @discardableResult
    mutating func cancel() -> TextTypingProgress {
        isCancelled = true
        pendingSequence = nil
        return progress
    }
}
