import CoreGraphics
import Foundation

/// Wire protocol and pure lookup tables shared by the NanoKVM local automation
/// Unix-domain socket server and the bundled `nanokvm-ctl` CLI.
enum AutomationProtocol {
    static let maxRequestBytes = 256 * 1024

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
    var outputPath: String?
}
