import CoreFoundation
import Foundation

enum TextTypingMode: String, Codable, Equatable {
    case ascii
    case altGBK = "alt-gbk"

    static func parse(_ raw: String) -> TextTypingMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ascii": return .ascii
        case "alt-gbk", "altgbk", "gbk", "unicode": return .altGBK
        default: return nil
        }
    }
}

enum PinyinCommitMode: String, Codable, Equatable {
    case space
    case enter
    case none

    static func parse(_ raw: String) -> PinyinCommitMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "space": return .space
        case "enter", "return": return .enter
        case "none", "raw": return PinyinCommitMode.none
        default: return nil
        }
    }
}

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
/// sequence is acknowledged. Only an acknowledged final release confirms a character.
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

    /// USB HID Keyboard/Keypad Page (0x07) usages for Keypad 0..9.
    static let keypadDigitUsages: [UInt8] = [98, 89, 90, 91, 92, 93, 94, 95, 96, 97]
    static let numLockUsage: UInt8 = 83

    private static let cp936Encoding: String.Encoding = {
        let cfEnc = CFStringEncoding(CFStringEncodings.dosChineseSimplif.rawValue)
        let nsEnc = CFStringConvertEncodingToNSStringEncoding(cfEnc)
        return String.Encoding(rawValue: nsEnc)
    }()

    static func asciiKey(for character: Character) -> (shift: Bool, usage: UInt8)? {
        guard let byte = character.asciiValue, (32...126).contains(byte) else { return nil }
        return ascii[byte]
    }

    /// Encode a non-ASCII scalar into a 2-byte big-endian Windows CP936/GBK decimal code
    /// suitable for Windows `Alt + Numpad` direct input (e.g. `中` -> `0xD6D0` -> `54992`).
    static func gbkCodePoint(for scalar: Unicode.Scalar) -> UInt16? {
        guard scalar.value > 127 else { return nil }
        guard let data = String(scalar).data(using: cp936Encoding, allowLossyConversion: false),
              data.count == 2 else { return nil }
        return (UInt16(data[0]) << 8) | UInt16(data[1])
    }

    static func keypadUsages(forDecimal code: UInt16) -> [UInt8] {
        String(code).utf8.compactMap { byte -> UInt8? in
            guard (48...57).contains(byte) else { return nil }
            return keypadDigitUsages[Int(byte - 48)]
        }
    }

    /// Convert Chinese text into an ASCII Pinyin keystroke sequence using macOS native
    /// `CFStringTransform` (zero third-party dependencies, zero PowerShell). Designed for
    /// non-CP936 / English-locale Windows hosts with Microsoft Pinyin Chinese IME active.
    static func pinyinSequence(for text: String, commit: PinyinCommitMode = .space,
                               allowMultiline: Bool = false) -> Result<String, TextTypingIssue> {
        let punctMap: [Unicode.Scalar: String] = [
            "，": ",", "。": ".", "？": "?", "！": "!", "：": ":", "；": ";",
            "（": "(", "）": ")", "、": "\\", "《": "<", "》": ">", "“": "\"", "”": "\""
        ]
        var out = ""
        var hanRun = ""

        func flushHanRun() {
            guard !hanRun.isEmpty else { return }
            let mutable = NSMutableString(string: hanRun) as CFMutableString
            CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
            CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
            let latin = (mutable as String).lowercased()
            let lettersOnly = latin.unicodeScalars.filter { (97...122).contains($0.value) }
            out.append(String(String.UnicodeScalarView(lettersOnly)))
            switch commit {
            case .space: out.append(" ")
            case .enter: out.append("\n")
            case .none: break
            }
            hanRun.removeAll(keepingCapacity: true)
        }

        for (index, scalar) in text.unicodeScalars.enumerated() {
            let pos = index + 1
            let v = scalar.value
            if v == 9 || v == 10 || v == 13 {
                if !allowMultiline {
                    return .failure(TextTypingIssue(position: pos, reason: "是换行或制表符，请加 --multiline。"))
                }
                flushHanRun()
                out.append(Character(scalar))
            } else if (32...126).contains(v) {
                flushHanRun()
                out.append(Character(scalar))
            } else if v < 32 || v == 127 {
                return .failure(TextTypingIssue(position: pos, reason: "是控制字符，无法转换拼音输入。"))
            } else if let mapped = punctMap[scalar] {
                flushHanRun()
                out.append(mapped)
            } else {
                // Check if CFStringTransform can produce Latin letters for this scalar.
                let probe = NSMutableString(string: String(scalar)) as CFMutableString
                CFStringTransform(probe, nil, kCFStringTransformToLatin, false)
                CFStringTransform(probe, nil, kCFStringTransformStripDiacritics, false)
                let hasLatin = (probe as String).lowercased().unicodeScalars.contains { (97...122).contains($0.value) }
                guard hasLatin else {
                    return .failure(TextTypingIssue(position: pos, reason: "无法转换为拼音序列（请改用中转 U 盘 usb-send-text）。"))
                }
                hanRun.append(Character(scalar))
            }
        }
        flushHanRun()
        return .success(out)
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

    static func validate(_ text: String, leds: KeyboardLEDs? = nil, allowMultiline: Bool = false,
                         mode: TextTypingMode = .ascii) -> TextTypingIssue? {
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
                if mode == .altGBK {
                    if gbkCodePoint(for: scalar) == nil {
                        return TextTypingIssue(position: position, reason: "超出 Windows GBK/CP936 编码范围，无法使用 Alt+小键盘直输（请改用中转 U 盘）。")
                    }
                } else {
                    return TextTypingIssue(position: position, reason: "超出可打印 ASCII 范围。")
                }
            }
        }
        if leds?.capsLock == true, let firstLetter {
            return TextTypingIssue(position: firstLetter, reason: "是字母，请先关闭被控机的 Caps Lock。")
        }
        return nil
    }

    private enum Item {
        case ascii(byte: UInt8, shift: Bool, usage: UInt8)
        case altGBK(digits: [UInt8])

        var isLetter: Bool {
            if case .ascii(let byte, _, _) = self {
                return (65...90).contains(byte) || (97...122).contains(byte)
            }
            return false
        }

        var isShiftedASCII: Bool {
            if case .ascii(_, let shift, _) = self { return shift }
            return false
        }

        var isAltGBK: Bool {
            if case .altGBK = self { return true }
            return false
        }
    }

    private static func buildItems(_ text: String, allowMultiline: Bool, mode: TextTypingMode) -> [Item] {
        var result: [Item] = []
        result.reserveCapacity(text.unicodeScalars.count)
        var afterCR = false
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if allowMultiline && v == 13 {
                if let key = ascii[10] { result.append(.ascii(byte: 10, shift: key.shift, usage: key.usage)) }
                afterCR = true
            } else if allowMultiline && v == 10 {
                if !afterCR, let key = ascii[10] {
                    result.append(.ascii(byte: 10, shift: key.shift, usage: key.usage))
                }
                afterCR = false
            } else {
                afterCR = false
                if v <= 127, let key = ascii[UInt8(v)] {
                    result.append(.ascii(byte: UInt8(v), shift: key.shift, usage: key.usage))
                } else if mode == .altGBK, let code = gbkCodePoint(for: scalar) {
                    result.append(.altGBK(digits: keypadUsages(forDecimal: code)))
                }
            }
        }
        return result
    }

    private enum Stage {
        case shift
        case down
        case up
        case altHold
        case altDigitDown(Int)
        case altDigitUp(Int)
        case altRelease
    }

    private let items: [Item]
    private let coalesceShift: Bool
    private var stage: Stage
    private var confirmed = 0
    private var uncertain = false
    private(set) var holdingShift = false
    private(set) var pendingSequence: UInt64?
    private(set) var isCancelled = false

    init(_ text: String, leds: KeyboardLEDs? = nil, allowMultiline: Bool = false,
         coalesceShift: Bool = false, mode: TextTypingMode = .ascii) throws {
        if let issue = Self.validate(text, leds: leds, allowMultiline: allowMultiline, mode: mode) { throw issue }
        items = Self.buildItems(text, allowMultiline: allowMultiline, mode: mode)
        self.coalesceShift = coalesceShift
        stage = Self.initialStage(for: items.first, keptShift: false)
    }

    private static func initialStage(for item: Item?, keptShift: Bool) -> Stage {
        guard let item else { return .down }
        switch item {
        case .ascii(_, let shift, _):
            if keptShift { return .down }
            return shift ? .shift : .down
        case .altGBK:
            return .altHold
        }
    }

    var isFinished: Bool { confirmed == items.count }
    var containsAltGBK: Bool { items.contains(where: \.isAltGBK) }
    var nextCharacterIsLetter: Bool {
        guard confirmed < items.count else { return false }
        return items[confirmed].isLetter
    }
    var lastLetterPosition: Int {
        guard let index = items.lastIndex(where: \.isLetter) else { return 0 }
        return index + 1
    }
    var progress: TextTypingProgress {
        TextTypingProgress(confirmedCount: confirmed, totalCount: items.count, uncertainInFlight: uncertain)
    }

    private func keepShiftForNext() -> Bool {
        guard coalesceShift, confirmed + 1 < items.count,
              items[confirmed].isShiftedASCII, items[confirmed + 1].isShiftedASCII else {
            return false
        }
        return true
    }

    mutating func nextReport(sequence: UInt64) -> KeyboardReport? {
        guard !isFinished, !isCancelled, pendingSequence == nil else { return nil }
        let item = items[confirmed]
        pendingSequence = sequence
        switch (item, stage) {
        case (.ascii, .shift):
            return KeyboardReport(modifiers: HIDModifiers.leftShift.rawValue)
        case (.ascii(_, let shift, let usage), .down):
            return KeyboardReport(modifiers: shift ? HIDModifiers.leftShift.rawValue : 0, keys: [usage])
        case (.ascii, .up):
            return keepShiftForNext() ? KeyboardReport(modifiers: HIDModifiers.leftShift.rawValue) : KeyboardReport()
        case (.altGBK, .altHold):
            return KeyboardReport(modifiers: HIDModifiers.leftOption.rawValue)
        case (.altGBK(let digits), .altDigitDown(let idx)):
            return KeyboardReport(modifiers: HIDModifiers.leftOption.rawValue, keys: [digits[idx]])
        case (.altGBK, .altDigitUp):
            return KeyboardReport(modifiers: HIDModifiers.leftOption.rawValue)
        case (.altGBK, .altRelease):
            return KeyboardReport()
        default:
            pendingSequence = nil
            return nil
        }
    }

    /// A cancelled, untouched queue item is safe. Even a partial key-down
    /// has to finish on the wire before the release barrier and is uncertain.
    mutating func didStartWriting(sequence: UInt64) {
        guard pendingSequence == sequence else { return }
        switch stage {
        case .down, .altDigitDown, .altRelease:
            uncertain = true
        default:
            break
        }
    }

    @discardableResult
    mutating func acknowledge(sequence: UInt64) -> Bool {
        guard pendingSequence == sequence, !isCancelled else { return false }
        pendingSequence = nil
        let item = items[confirmed]
        switch (item, stage) {
        case (.ascii, .shift):
            stage = .down
        case (.ascii, .down):
            uncertain = true
            stage = .up
        case (.ascii, .up):
            let keptShift = keepShiftForNext()
            holdingShift = keptShift
            uncertain = false
            confirmed += 1
            if !isFinished {
                stage = Self.initialStage(for: items[confirmed], keptShift: keptShift)
            }
        case (.altGBK(let digits), .altHold):
            stage = digits.isEmpty ? .altRelease : .altDigitDown(0)
        case (.altGBK, .altDigitDown(let idx)):
            uncertain = true
            stage = .altDigitUp(idx)
        case (.altGBK(let digits), .altDigitUp(let idx)):
            stage = (idx + 1 < digits.count) ? .altDigitDown(idx + 1) : .altRelease
        case (.altGBK, .altRelease):
            holdingShift = false
            uncertain = false
            confirmed += 1
            if !isFinished {
                stage = Self.initialStage(for: items[confirmed], keptShift: false)
            }
        default:
            return false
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
