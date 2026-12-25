import CoreGraphics
import Foundation

/// Validation error with a clear user-facing message shared by CLI and server.
struct AutomationValidationError: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum AutomationMouseButton: String, Codable, Equatable, CaseIterable {
    case left
    case right
    case middle

    var hidMask: UInt8 {
        switch self {
        case .left: return 0x01
        case .right: return 0x02
        case .middle: return 0x04
        }
    }

    static func parse(_ raw: String) -> AutomationMouseButton? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "left", "l", "1": return .left
        case "right", "r", "2": return .right
        case "middle", "m", "3": return .middle
        default: return nil
        }
    }
}

struct AutomationMousePoint: Equatable {
    let normX: Double
    let normY: Double
    let hidX: UInt16
    let hidY: UInt16
}

enum AutomationHIDStep: Equatable {
    case keyboard(KeyboardReport)
    case mouse(AbsoluteMouseReport, motion: Bool)
    case delayMs(Int)
}

struct AutomationPostObservation: Equatable {
    let delayMs: Int
    let screenshotPath: String?
    let runOCR: Bool
    let includeBoxes: Bool
    let region: AutomationRegion?

    var needsFrame: Bool { screenshotPath != nil || runOCR }
    var hasAny: Bool { delayMs > 0 || needsFrame }
}

struct AutomationOCRItem: Codable, Equatable {
    let text: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let px: Int
    let py: Int
    let pwidth: Int
    let pheight: Int
    let cx: Int
    let cy: Int
}

/// Wire protocol and pure lookup tables shared by the NanoKVM local automation
/// Unix-domain socket server and the bundled `nanokvm-ctl` CLI.
enum AutomationProtocol {
    static let maxRequestBytes = 256 * 1024
    static let maxAfterDelayMs = 10_000
    static let defaultObservationDelayMs = 150
    static let maxDragSteps = 200
    static let maxDragDurationMs = 10_000
    static let defaultDragSteps = 10
    static let defaultDragDurationMs = 180
    static let maxScrollRepeat = 100
    static let maxScrollDelta = 508

    static let interactiveCommands: Set<String> = [
        "click", "double-click", "right-click", "move", "drag", "scroll",
        "press-key", "send-combo", "type-text"
    ]

    static func defaultSocketURL() -> URL {
        if let override = ProcessInfo.processInfo.environment["NANOKVM_CONTROL_SOCK"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let preferred = appSupport
            .appendingPathComponent("NanoKVM-PixelWindow", isDirectory: true)
            .appendingPathComponent("control.sock")
        if preferred.path.utf8.count < 96 { return preferred }
        return URL(fileURLWithPath: "/tmp/nanokvm-ctl-\(getuid())", isDirectory: true)
            .appendingPathComponent("control.sock")
    }

    static func specialCombo(named raw: String) -> SpecialKeyCombo? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        switch normalized {
        case "ctrl-alt-del", "ctrl-alt-delete", "cad": return .ctrlAltDelete
        case "win-l", "super-l", "lock": return .winL
        case "alt-tab": return .altTab
        case "print-screen", "prtsc", "printscreen": return .printScreen
        case "ctrl-shift-esc", "ctrl-shift-escape", "taskmgr": return .ctrlShiftEsc
        case "win-tab", "super-tab": return .winTab
        case "win-d", "super-d": return .winD
        case "win-e", "super-e": return .winE
        case "win-v", "super-v": return .winV
        case "win-shift-s", "super-shift-s": return .winShiftS
        case "alt-f4": return .altF4
        case "ctrl-alt-tab": return .ctrlAltTab
        default: return nil
        }
    }

    static func parseModifier(_ raw: String) -> HIDModifiers? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ctrl", "control", "lctrl", "leftctrl", "leftcontrol": return .leftControl
        case "rctrl", "rightctrl", "rightcontrol": return .rightControl
        case "shift", "lshift", "leftshift": return .leftShift
        case "rshift", "rightshift": return .rightShift
        case "alt", "option", "opt", "lalt", "leftalt", "leftoption": return .leftOption
        case "ralt", "rightalt", "rightoption": return .rightOption
        case "win", "super", "cmd", "command", "meta", "gui", "lwin", "leftwin", "leftcommand": return .leftCommand
        case "rwin", "rightwin", "rightcommand": return .rightCommand
        default: return nil
        }
    }

    /// Parse modifiers allowed for mouse clicks. Rejects Win/Command so a click
    /// can never accidentally emit a solo Win press and pop up the Start Menu.
    static func parseMouseModifiers(_ rawModifiers: [String]) -> Result<HIDModifiers, AutomationValidationError> {
        var mods = HIDModifiers()
        for raw in rawModifiers where !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let mod = parseModifier(raw) else {
                return .failure(AutomationValidationError("无效的鼠标修饰键：\(raw)（仅支持 ctrl, shift, alt）。"))
            }
            guard mod.isDisjoint(with: .command) else {
                return .failure(AutomationValidationError("鼠标点击禁止附带 Win/Command 修饰键（避免误触发开始菜单），请仅使用 ctrl, shift, alt。"))
            }
            mods.insert(mod)
        }
        return .success(mods)
    }

    /// Resolve a symbolic key name or single printable US ASCII character to
    /// exact USB HID (usage, implicit shift). Never relies on macOS CUA key maps.
    static func resolveKey(_ raw: String) -> (usage: UInt8, shift: Bool)? {
        if raw.count == 1, let ch = raw.first, let mapped = TextTyper.asciiKey(for: ch) {
            return (mapped.usage, mapped.shift)
        }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if key.count == 1, let ch = key.first, let mapped = TextTyper.asciiKey(for: ch) {
            return (mapped.usage, mapped.shift)
        }
        let table: [String: (UInt8, Bool)] = [
            "enter": (40, false), "return": (40, false),
            "esc": (41, false), "escape": (41, false),
            "backspace": (42, false), "bs": (42, false),
            "tab": (43, false),
            "space": (44, false),
            "minus": (45, false), "dash": (45, false), "hyphen": (45, false),
            "underscore": (45, true),
            "equal": (46, false), "equals": (46, false),
            "plus": (46, true),
            "leftbracket": (47, false), "lbracket": (47, false),
            "rightbracket": (48, false), "rbracket": (48, false),
            "backslash": (49, false),
            "semicolon": (51, false), "colon": (51, true),
            "quote": (52, false), "apostrophe": (52, false),
            "grave": (53, false), "backtick": (53, false), "tilde": (53, true),
            "comma": (54, false), "period": (55, false), "dot": (55, false),
            "slash": (56, false), "question": (56, true),
            "capslock": (57, false),
            "f1": (58, false), "f2": (59, false), "f3": (60, false), "f4": (61, false),
            "f5": (62, false), "f6": (63, false), "f7": (64, false), "f8": (65, false),
            "f9": (66, false), "f10": (67, false), "f11": (68, false), "f12": (69, false),
            "printscreen": (70, false), "prtsc": (70, false),
            "insert": (73, false), "home": (74, false),
            "pageup": (75, false), "pgup": (75, false),
            "delete": (76, false), "del": (76, false), "forwarddelete": (76, false),
            "end": (77, false),
            "pagedown": (78, false), "pgdn": (78, false),
            "right": (79, false), "arrowright": (79, false),
            "left": (80, false), "arrowleft": (80, false),
            "down": (81, false), "arrowdown": (81, false),
            "up": (82, false), "arrowup": (82, false),
            "menu": (101, false), "application": (101, false)
        ]
        return table[key]
    }

    static func buildKeyChordReports(key rawKey: String, modifiers rawModifiers: [String]) -> [KeyboardReport]? {
        guard let resolved = resolveKey(rawKey) else { return nil }
        var mods = HIDModifiers()
        if resolved.shift { mods.insert(.leftShift) }
        for item in rawModifiers where !item.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let mod = parseModifier(item) else { return nil }
            mods.insert(mod)
        }
        let pressed = KeyboardReport(modifiers: mods.rawValue, keys: [resolved.usage])
        if mods.isEmpty { return [pressed, KeyboardReport()] }
        let held = KeyboardReport(modifiers: mods.rawValue)
        return [held, pressed, held, KeyboardReport()]
    }

    /// Resolve raw video-frame pixel coordinates (`0..<videoWidth`, `0..<videoHeight`)
    /// or normalized top-left coordinates (`0...1`) into CH9329 absolute coordinates (`0...4095`).
    static func resolveMouseCoordinate(x: Double, y: Double, normalized: Bool,
                                       videoWidth: Int, videoHeight: Int) -> Result<AutomationMousePoint, AutomationValidationError> {
        guard x.isFinite, y.isFinite else {
            return .failure(AutomationValidationError("鼠标坐标必须是有效数字。"))
        }
        let normX: Double
        let normY: Double
        if normalized {
            guard x >= 0, x <= 1, y >= 0, y <= 1 else {
                return .failure(AutomationValidationError("归一化坐标超出 [0, 1] 范围：(\(x), \(y))。"))
            }
            normX = x
            normY = y
        } else {
            guard videoWidth > 0, videoHeight > 0 else {
                return .failure(AutomationValidationError("当前视频分辨率无效（\(videoWidth)×\(videoHeight)），无法换算像素坐标。"))
            }
            guard x >= 0, x < Double(videoWidth), y >= 0, y < Double(videoHeight) else {
                return .failure(AutomationValidationError("像素坐标超出当前画面范围 [0..<\(videoWidth), 0..<\(videoHeight)]：(\(x), \(y))。"))
            }
            normX = min(1.0, max(0.0, x / Double(videoWidth)))
            normY = min(1.0, max(0.0, y / Double(videoHeight)))
        }
        let hidX = UInt16((normX * 4095.0).rounded())
        let hidY = UInt16((normY * 4095.0).rounded())
        return .success(AutomationMousePoint(normX: normX, normY: normY, hidX: hidX, hidY: hidY))
    }

    static func buildMoveSteps(to point: AutomationMousePoint) -> [AutomationHIDStep] {
        [.mouse(AbsoluteMouseReport(x: point.hidX, y: point.hidY, buttons: 0), motion: true)]
    }

    static func buildClickSteps(at point: AutomationMousePoint, button: AutomationMouseButton,
                                count: Int, modifiers: HIDModifiers = []) -> Result<[AutomationHIDStep], AutomationValidationError> {
        guard (1...3).contains(count) else {
            return .failure(AutomationValidationError("--count 仅支持 1、2 或 3。"))
        }
        guard modifiers.isDisjoint(with: .command) else {
            return .failure(AutomationValidationError("鼠标点击禁止附带 Win/Command 修饰键。"))
        }
        var steps: [AutomationHIDStep] = []
        if !modifiers.isEmpty {
            steps.append(.keyboard(KeyboardReport(modifiers: modifiers.rawValue)))
            steps.append(.delayMs(15))
        }
        // Move to exact target first with buttons released.
        steps.append(.mouse(AbsoluteMouseReport(x: point.hidX, y: point.hidY, buttons: 0), motion: false))
        for clickIndex in 0..<count {
            if clickIndex > 0 { steps.append(.delayMs(35)) }
            steps.append(.mouse(AbsoluteMouseReport(x: point.hidX, y: point.hidY, buttons: button.hidMask), motion: false))
            steps.append(.delayMs(25))
            steps.append(.mouse(AbsoluteMouseReport(x: point.hidX, y: point.hidY, buttons: 0), motion: false))
        }
        if !modifiers.isEmpty {
            steps.append(.delayMs(15))
            steps.append(.keyboard(KeyboardReport()))
        }
        return .success(steps)
    }

    static func buildDragSteps(from: AutomationMousePoint, to: AutomationMousePoint,
                               button: AutomationMouseButton = .left,
                               steps count: Int = defaultDragSteps,
                               durationMs: Int = defaultDragDurationMs) -> Result<[AutomationHIDStep], AutomationValidationError> {
        guard button == .left || button == .right else {
            return .failure(AutomationValidationError("drag 的 --button 仅支持 left 或 right。"))
        }
        guard (1...maxDragSteps).contains(count) else {
            return .failure(AutomationValidationError("drag 的 --steps 范围应为 1–\(maxDragSteps)。"))
        }
        guard (0...maxDragDurationMs).contains(durationMs) else {
            return .failure(AutomationValidationError("drag 的 --duration-ms 范围应为 0–\(maxDragDurationMs)。"))
        }
        var result: [AutomationHIDStep] = [
            .mouse(AbsoluteMouseReport(x: from.hidX, y: from.hidY, buttons: 0), motion: false),
            .delayMs(15),
            .mouse(AbsoluteMouseReport(x: from.hidX, y: from.hidY, buttons: button.hidMask), motion: false),
            .delayMs(25)
        ]
        var elapsed = 0
        for step in 1...count {
            let t = Double(step) / Double(count)
            let ix = UInt16((Double(from.hidX) + Double(Int(to.hidX) - Int(from.hidX)) * t).rounded())
            let iy = UInt16((Double(from.hidY) + Double(Int(to.hidY) - Int(from.hidY)) * t).rounded())
            if durationMs > 0 {
                let target = Int((Double(durationMs) * t).rounded())
                let delta = max(0, target - elapsed)
                elapsed = target
                if delta > 0 { result.append(.delayMs(delta)) }
            }
            // Final destination uses motion: false so SerialMachine never coalesces it away.
            result.append(.mouse(AbsoluteMouseReport(x: ix, y: iy, buttons: button.hidMask), motion: step < count))
        }
        result.append(.delayMs(20))
        result.append(.mouse(AbsoluteMouseReport(x: to.hidX, y: to.hidY, buttons: 0), motion: false))
        return .success(result)
    }

    static func buildScrollSteps(at point: AutomationMousePoint, moveFirst: Bool,
                                 delta: Int, repeatCount: Int = 1) -> Result<[AutomationHIDStep], AutomationValidationError> {
        guard delta != 0 else {
            return .failure(AutomationValidationError("scroll 的 --delta 不能为 0。"))
        }
        guard abs(delta) <= maxScrollDelta else {
            return .failure(AutomationValidationError("scroll 的 --delta 绝对值不能超过 \(maxScrollDelta)。"))
        }
        guard (1...maxScrollRepeat).contains(repeatCount) else {
            return .failure(AutomationValidationError("scroll 的 --repeat 范围应为 1–\(maxScrollRepeat)。"))
        }
        var chunks: [Int8] = []
        var rest = delta
        while rest != 0 {
            let step = AbsoluteMouseReport.wheelStep(rest)
            chunks.append(step)
            rest -= Int(step)
        }
        var result: [AutomationHIDStep] = []
        if moveFirst {
            result.append(.mouse(AbsoluteMouseReport(x: point.hidX, y: point.hidY, buttons: 0), motion: false))
            result.append(.delayMs(15))
        }
        for i in 0..<repeatCount {
            if i > 0 { result.append(.delayMs(25)) }
            for chunk in chunks {
                result.append(.mouse(AbsoluteMouseReport(x: point.hidX, y: point.hidY, buttons: 0, wheel: chunk), motion: false))
            }
        }
        return .success(result)
    }

    /// Convert an Apple Vision normalized bottom-left bounding box (relative to the cropped
    /// image if `cropPixelRect` is set, or the full frame otherwise) into full-frame
    /// top-left normalized + raw pixel + center pixel coordinates.
    static func convertVisionBox(text: String, visionBox: CGRect,
                                 fullWidth: Int, fullHeight: Int,
                                 cropPixelRect: CGRect? = nil) -> AutomationOCRItem {
        let safeW = max(1, fullWidth)
        let safeH = max(1, fullHeight)
        let originRect = cropPixelRect ?? CGRect(x: 0, y: 0, width: CGFloat(safeW), height: CGFloat(safeH))

        let lx = min(max(0.0, Double(visionBox.minX)), 1.0)
        let ly = min(max(0.0, 1.0 - Double(visionBox.maxY)), 1.0)
        let lw = min(max(0.0, Double(visionBox.width)), 1.0 - lx)
        let lh = min(max(0.0, Double(visionBox.height)), 1.0 - ly)

        let exactPX = Double(originRect.minX) + lx * Double(originRect.width)
        let exactPY = Double(originRect.minY) + ly * Double(originRect.height)
        let exactPW = lw * Double(originRect.width)
        let exactPH = lh * Double(originRect.height)

        func round6(_ v: Double) -> Double { (v * 1_000_000.0).rounded() / 1_000_000.0 }
        let fullW = Double(safeW)
        let fullH = Double(safeH)
        let nx = round6(min(max(0.0, exactPX / fullW), 1.0))
        let ny = round6(min(max(0.0, exactPY / fullH), 1.0))
        let nw = round6(min(max(0.0, exactPW / fullW), 1.0 - nx))
        let nh = round6(min(max(0.0, exactPH / fullH), 1.0 - ny))

        let px = min(max(0, Int(exactPX.rounded(.down))), safeW - 1)
        let py = min(max(0, Int(exactPY.rounded(.down))), safeH - 1)
        let pwidth = max(1, min(safeW - px, Int(exactPW.rounded(.up))))
        let pheight = max(1, min(safeH - py, Int(exactPH.rounded(.up))))
        let cx = min(max(0, Int((exactPX + exactPW / 2.0).rounded())), safeW - 1)
        let cy = min(max(0, Int((exactPY + exactPH / 2.0).rounded())), safeH - 1)

        return AutomationOCRItem(
            text: text,
            x: nx, y: ny, width: nw, height: nh,
            px: px, py: py, pwidth: pwidth, pheight: pheight,
            cx: cx, cy: cy
        )
    }

    static func resolvePostObservation(for request: AutomationRequest) -> Result<AutomationPostObservation, AutomationValidationError> {
        let hasDelay = request.afterDelayMs != nil
        let hasShot = request.afterScreenshot != nil
        let hasOCR = request.afterOCR == true
        let hasRegion = request.afterRegion != nil
        let hasBoxes = request.includeBoxes == true

        let isInteractive = interactiveCommands.contains(request.command)
        if !isInteractive {
            if hasDelay || hasShot || hasOCR || hasRegion {
                return .failure(AutomationValidationError("命令 \(request.command) 不支持 --after-* 后置观测参数。"))
            }
            return .success(AutomationPostObservation(delayMs: 0, screenshotPath: nil, runOCR: false, includeBoxes: false, region: nil))
        }

        if let delay = request.afterDelayMs {
            guard (0...maxAfterDelayMs).contains(delay) else {
                return .failure(AutomationValidationError("--after-delay-ms 范围应为 0–\(maxAfterDelayMs)。"))
            }
        }
        if let path = request.afterScreenshot, path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(AutomationValidationError("--after-screenshot 路径不能为空。"))
        }
        if let region = request.afterRegion {
            guard hasShot || hasOCR else {
                return .failure(AutomationValidationError("--after-region 需要配合 --after-screenshot 或 --after-ocr 使用。"))
            }
            guard region.cgRect != nil else {
                return .failure(AutomationValidationError("无效的 --after-region 归一化区域。"))
            }
        }
        if hasBoxes && !hasOCR {
            return .failure(AutomationValidationError("交互命令中使用 --boxes 时需要同时指定 --after-ocr。"))
        }
        let effectiveDelay = request.afterDelayMs ?? ((hasShot || hasOCR) ? defaultObservationDelayMs : 0)
        return .success(AutomationPostObservation(
            delayMs: effectiveDelay,
            screenshotPath: request.afterScreenshot,
            runOCR: hasOCR,
            includeBoxes: hasBoxes,
            region: request.afterRegion
        ))
    }
}

struct AutomationRegion: Codable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    var cgRect: CGRect? {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
              width > 0, height > 0, x >= 0, y >= 0, x + width <= 1.0001, y + height <= 1.0001 else {
            return nil
        }
        return CGRect(x: x, y: y, width: min(width, 1 - x), height: min(height, 1 - y))
    }

    static func parse(_ value: String) -> AutomationRegion? {
        let parts = value.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 4 else { return nil }
        let r = AutomationRegion(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
        return r.cgRect == nil ? nil : r
    }
}

struct AutomationRequest: Codable, Equatable {
    let command: String
    var text: String?
    var allowMultiline: Bool?
    var isSecret: Bool?
    var wait: Bool?
    var timeoutSeconds: Double?
    var combo: String?
    var key: String?
    var modifiers: [String]?
    var region: AutomationRegion?
    var outputPath: String?
    var viewOnly: Bool?
    var frozen: Bool?
    var zoom: Double?
    var backgroundControl: Bool?
    var mappingMode: String?
    // v1.4.2 mouse control fields
    var x: Double?
    var y: Double?
    var fromX: Double?
    var fromY: Double?
    var toX: Double?
    var toY: Double?
    var normalized: Bool?
    var button: String?
    var count: Int?
    var steps: Int?
    var durationMs: Int?
    var delta: Int?
    var repeatCount: Int?
    // v1.4.2 OCR boxes & post-action observation fields
    var includeBoxes: Bool?
    var afterDelayMs: Int?
    var afterScreenshot: String?
    var afterOCR: Bool?
    var afterRegion: AutomationRegion?
}

struct AutomationFrontmostApp: Codable, Equatable {
    let bundleId: String?
    let name: String?
}

struct AutomationTypingStatus: Codable, Equatable {
    let active: Bool
    let jobId: String?
    let state: String
    let confirmedCount: Int
    let totalCount: Int
    let uncertainInFlight: Bool
    let isSecret: Bool
    let error: String?
}

struct AutomationResponse: Codable, Equatable {
    let ok: Bool
    var error: String?
    var version: String?
    var build: String?
    var commit: String?
    var routingState: String?
    var videoLive: Bool?
    var videoWidth: Int?
    var videoHeight: Int?
    var videoMetrics: String?
    var serialPhase: String?
    var serialPath: String?
    var targetAttached: Bool?
    var capsLock: Bool?
    var numLock: Bool?
    var backgroundControl: Bool?
    var viewOnly: Bool?
    var frozen: Bool?
    var magnification: Double?
    var mappingMode: String?
    var suppressedBackgroundWinClicks: Int?
    var suppressedBackgroundSoloWinTaps: Int?
    var frontmostApp: AutomationFrontmostApp?
    var frontmostAppBefore: AutomationFrontmostApp?
    var frontmostAppAfter: AutomationFrontmostApp?
    var typing: AutomationTypingStatus?
    var elapsedMs: Int?
    var text: String?
    var lines: [String]?
    var items: [AutomationOCRItem]?
    var outputPath: String?
    var outputWidth: Int?
    var outputHeight: Int?
    var hidX: Int?
    var hidY: Int?
}

/// Pure CLI argument parser shared by `nanokvm-ctl` and unit tests.
enum AutomationCLIParser {
    enum ParseOutcome: Equatable {
        case help
        case request(AutomationRequest, socketPath: String, readTimeoutSeconds: Int)
        case failure(String)
    }

    private static func parseBool(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "on", "true", "1", "yes": return true
        case "off", "false", "0", "no": return false
        default: return nil
        }
    }

    static func parse(
        _ args: [String],
        defaultSocketPath: String = AutomationProtocol.defaultSocketURL().path,
        readStdin: () -> String? = {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)
        },
        readFile: (String) -> String? = { path in
            try? String(contentsOfFile: path, encoding: .utf8)
        }
    ) -> ParseOutcome {
        guard let cmd = args.first else { return .help }
        if cmd == "-h" || cmd == "--help" { return .help }
        let rest = Array(args.dropFirst())

        var req = AutomationRequest(command: cmd)
        var readTimeout = 30
        var socketPath = defaultSocketPath
        var useStdin = false
        var filePath: String?
        var positional: [String] = []

        func nextArg(_ index: inout Int, _ flag: String) -> String? {
            index += 1
            guard index < rest.count else { return nil }
            return rest[index]
        }

        var i = 0
        while i < rest.count {
            let arg = rest[i]
            switch arg {
            case "--socket":
                guard let v = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                socketPath = v
            case "--multiline":
                req.allowMultiline = true
            case "--wait":
                req.wait = true
            case "--timeout":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let sec = Double(raw), sec.isFinite, sec > 0 else { return .failure("--timeout 必须是正数。") }
                req.timeoutSeconds = sec
                readTimeout = Int(ceil(sec)) + 5
            case "--text":
                guard let v = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                req.text = v
            case "--file":
                guard let v = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                filePath = v
            case "--stdin":
                useStdin = true
            case "--modifiers":
                guard let v = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                req.modifiers = v.split(separator: ",").map(String.init)
            case "--region":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let region = AutomationRegion.parse(raw) else {
                    return .failure("--region 格式应为 x,y,w,h（归一化 0..1）。")
                }
                req.region = region
            case "--out":
                guard let v = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                req.outputPath = v
            case "--view-only":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let v = parseBool(raw) else { return .failure("--view-only 仅支持 on/off。") }
                req.viewOnly = v
            case "--freeze":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let v = parseBool(raw) else { return .failure("--freeze 仅支持 on/off。") }
                req.frozen = v
            case "--zoom":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let v = Double(raw), v.isFinite, v >= 1.0, v <= 4.0 else {
                    return .failure("--zoom 范围应为 1.0–4.0。")
                }
                req.zoom = v
            case "--background-control":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let v = parseBool(raw) else { return .failure("--background-control 仅支持 on/off。") }
                req.backgroundControl = v
            case "--mapping":
                guard let v = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                req.mappingMode = v
            case "--x":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let v = Double(raw), v.isFinite else { return .failure("--x 必须是有效数字。") }
                req.x = v
            case "--y":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let v = Double(raw), v.isFinite else { return .failure("--y 必须是有效数字。") }
                req.y = v
            case "--from-x":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let v = Double(raw), v.isFinite else { return .failure("--from-x 必须是有效数字。") }
                req.fromX = v
            case "--from-y":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let v = Double(raw), v.isFinite else { return .failure("--from-y 必须是有效数字。") }
                req.fromY = v
            case "--to-x":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let v = Double(raw), v.isFinite else { return .failure("--to-x 必须是有效数字。") }
                req.toX = v
            case "--to-y":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let v = Double(raw), v.isFinite else { return .failure("--to-y 必须是有效数字。") }
                req.toY = v
            case "--norm":
                req.normalized = true
            case "--button":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let btn = AutomationMouseButton.parse(raw) else {
                    return .failure("--button 仅支持 left、right 或 middle。")
                }
                req.button = btn.rawValue
            case "--count":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let n = Int(raw), (1...3).contains(n) else {
                    return .failure("--count 仅支持 1、2 或 3。")
                }
                req.count = n
            case "--steps":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let n = Int(raw), (1...AutomationProtocol.maxDragSteps).contains(n) else {
                    return .failure("--steps 范围应为 1–\(AutomationProtocol.maxDragSteps)。")
                }
                req.steps = n
            case "--duration-ms":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let ms = Int(raw), (0...AutomationProtocol.maxDragDurationMs).contains(ms) else {
                    return .failure("--duration-ms 范围应为 0–\(AutomationProtocol.maxDragDurationMs)。")
                }
                req.durationMs = ms
            case "--delta":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let d = Int(raw), d != 0, abs(d) <= AutomationProtocol.maxScrollDelta else {
                    return .failure("--delta 必须为非零整数且绝对值不超过 \(AutomationProtocol.maxScrollDelta)。")
                }
                req.delta = d
            case "--repeat":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let n = Int(raw), (1...AutomationProtocol.maxScrollRepeat).contains(n) else {
                    return .failure("--repeat 范围应为 1–\(AutomationProtocol.maxScrollRepeat)。")
                }
                req.repeatCount = n
            case "--boxes":
                req.includeBoxes = true
            case "--after-delay-ms":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let ms = Int(raw), (0...AutomationProtocol.maxAfterDelayMs).contains(ms) else {
                    return .failure("--after-delay-ms 范围应为 0–\(AutomationProtocol.maxAfterDelayMs)。")
                }
                req.afterDelayMs = ms
            case "--after-screenshot":
                guard let v = nextArg(&i, arg), !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .failure("参数 \(arg) 缺少有效路径。")
                }
                req.afterScreenshot = v
            case "--after-ocr":
                req.afterOCR = true
            case "--after-region":
                guard let raw = nextArg(&i, arg) else { return .failure("参数 \(arg) 缺少取值。") }
                guard let region = AutomationRegion.parse(raw) else {
                    return .failure("--after-region 格式应为 x,y,w,h（归一化 0..1）。")
                }
                req.afterRegion = region
            case "-h", "--help":
                return .help
            default:
                if arg.hasPrefix("-") { return .failure("未知参数：\(arg)") }
                positional.append(arg)
            }
            i += 1
        }

        switch cmd {
        case "status", "cancel-typing", "reconnect-video", "reconnect-input", "set":
            if req.includeBoxes == true {
                return .failure("--boxes 仅适用于 ocr 或配合 --after-ocr 使用。")
            }
        case "type-text", "type-secret":
            if cmd == "type-secret" {
                req.isSecret = true
                req.allowMultiline = false
                if req.includeBoxes == true {
                    return .failure("type-secret 不支持 --boxes。")
                }
            }
            if useStdin {
                guard let text = readStdin() else { return .failure("标准输入不是有效 UTF-8 文本。") }
                req.text = text
            } else if let filePath {
                guard cmd != "type-secret" else { return .failure("type-secret 仅允许 --stdin 输入，禁止从磁盘文件读取。") }
                guard let text = readFile(filePath) else { return .failure("无法读取文本文件：\(filePath)") }
                req.text = text
            } else if req.text == nil {
                return .failure("\(cmd) 需要通过 --stdin、--text 或 --file 提供文本。")
            }
        case "send-combo":
            guard let name = positional.first else { return .failure("send-combo 需要组合键名称。") }
            req.combo = name
        case "press-key":
            guard let key = positional.first else { return .failure("press-key 需要键名。") }
            req.key = key
        case "move":
            guard req.x != nil, req.y != nil else { return .failure("move 需要同时提供 --x 与 --y。") }
        case "click", "double-click", "right-click":
            guard req.x != nil, req.y != nil else { return .failure("\(cmd) 需要同时提供 --x 与 --y。") }
            if cmd == "double-click" && req.count == nil { req.count = 2 }
            if cmd == "right-click" && req.button == nil { req.button = AutomationMouseButton.right.rawValue }
            if let mods = req.modifiers {
                if case .failure(let err) = AutomationProtocol.parseMouseModifiers(mods) {
                    return .failure(err.message)
                }
            }
        case "drag":
            guard req.fromX != nil, req.fromY != nil, req.toX != nil, req.toY != nil else {
                return .failure("drag 需要提供 --from-x、--from-y、--to-x 与 --to-y。")
            }
            if let btnRaw = req.button, let btn = AutomationMouseButton.parse(btnRaw), btn == .middle {
                return .failure("drag 的 --button 仅支持 left 或 right。")
            }
        case "scroll":
            guard req.delta != nil else { return .failure("scroll 需要提供 --delta <int>。") }
            if (req.x == nil) != (req.y == nil) {
                return .failure("scroll 的 --x 与 --y 必须同时提供或同时省略。")
            }
        case "ocr":
            readTimeout = max(readTimeout, 30)
        case "screenshot":
            guard req.outputPath != nil else { return .failure("screenshot 需要 --out <path>。") }
            if req.includeBoxes == true {
                return .failure("--boxes 仅适用于 ocr 或配合 --after-ocr 使用。")
            }
        default:
            return .help
        }

        if req.region != nil && cmd != "ocr" && cmd != "screenshot" {
            return .failure("--region 仅适用于 ocr 与 screenshot；交互命令的后置裁剪请使用 --after-region。")
        }

        let obs: AutomationPostObservation
        switch AutomationProtocol.resolvePostObservation(for: req) {
        case .success(let resolved):
            obs = resolved
        case .failure(let err):
            return .failure(err.message)
        }

        // Adjust socket read timeout for typing, drag duration, and post-action observation.
        if (cmd == "type-text" || cmd == "type-secret") && (req.wait == true || obs.hasAny) {
            if req.timeoutSeconds == nil {
                let count = req.text?.utf8.count ?? 0
                let estimate = max(20, Int(ceil(Double(count) * 0.12)) + 15)
                req.timeoutSeconds = Double(estimate)
                readTimeout = max(readTimeout, estimate + 5)
            }
        }
        var extraSeconds = 0
        if cmd == "drag" {
            let dur = req.durationMs ?? AutomationProtocol.defaultDragDurationMs
            extraSeconds += Int(ceil(Double(dur) / 1000.0)) + 2
        }
        if obs.hasAny {
            extraSeconds += Int(ceil(Double(obs.delayMs) / 1000.0))
            if obs.runOCR { extraSeconds += 25 }
            else if obs.screenshotPath != nil { extraSeconds += 10 }
        }
        if extraSeconds > 0 {
            readTimeout = max(readTimeout, (req.timeoutSeconds.map { Int(ceil($0)) } ?? 25) + extraSeconds + 5)
        }

        return .request(req, socketPath: socketPath, readTimeoutSeconds: readTimeout)
    }
}
