enum InputRoutingState: Equatable {
    case waitingForVideo, videoOffline(String), keyboardOffline(String), checkingKeyboard
    case waitingForTarget, sheetOpen, menuOpen, windowInactive, canvasUnfocused
    case resizeMode, typingText, pairingUnconfirmed, forwarding

    var allowsForwarding: Bool { self == .forwarding }

    var statusSummary: String {
        switch self {
        case .waitingForVideo: return "等待视频画面"
        case .videoOffline: return "视频已离线"
        case .keyboardOffline: return "键鼠已离线"
        case .checkingKeyboard: return "正在检查键鼠连接"
        case .waitingForTarget: return "等待 Target USB 连接"
        case .sheetOpen: return "对话框已打开，暂停转发"
        case .menuOpen: return "菜单已打开，暂停转发"
        case .windowInactive: return "窗口未激活，暂停转发"
        case .canvasUnfocused: return "画面未获得焦点，暂停转发"
        case .resizeMode: return "正在调整窗口，暂停转发"
        case .typingText: return "正在键入文本，暂停手动输入"
        case .pairingUnconfirmed: return "视频设备已变更，请从「控制」菜单重新确认键鼠串口"
        case .forwarding: return "键鼠正在转发"
        }
    }

    var pauseReason: String? {
        switch self {
        case .forwarding: return nil
        case .videoOffline(let reason), .keyboardOffline(let reason):
            return reason.isEmpty ? statusSummary : reason
        default: return statusSummary
        }
    }
}

struct HIDModifiers: OptionSet {
    let rawValue: UInt8

    init(rawValue: UInt8) { self.rawValue = rawValue }

    static let leftControl = Self(rawValue: 0x01)
    static let leftShift = Self(rawValue: 0x02)
    static let leftOption = Self(rawValue: 0x04)
    static let leftCommand = Self(rawValue: 0x08)
    static let rightControl = Self(rawValue: 0x10)
    static let rightShift = Self(rawValue: 0x20)
    static let rightOption = Self(rawValue: 0x40)
    static let rightCommand = Self(rawValue: 0x80)
    static let command: Self = [.leftCommand, .rightCommand]
    static let option: Self = [.leftOption, .rightOption]

    /// Raw NSEvent flags. The low bits are the NX_DEVICE* masks from
    /// IOLLEvent.h. Quartz-generated events can supply just the generic bits.
    init(macFlags: UInt) {
        self = []
        func pair(_ generic: UInt, _ left: UInt, _ right: UInt, _ l: Self, _ r: Self) {
            if macFlags & left != 0 { insert(l) }
            if macFlags & right != 0 { insert(r) }
            if macFlags & generic != 0 && macFlags & (left | right) == 0 { insert(l) }
        }
        pair(0x40000, 0x01, 0x2000, .leftControl, .rightControl)
        pair(0x20000, 0x02, 0x04, .leftShift, .rightShift)
        pair(0x80000, 0x20, 0x40, .leftOption, .rightOption)
        pair(0x100000, 0x08, 0x10, .leftCommand, .rightCommand)
    }
}

enum KeyEquivalentDecision: Equatable {
    case macPaste, passToAppKit, forwardToRemote
}

enum SpecialKeyCombo: CaseIterable {
    case ctrlAltDelete, winL, altTab, printScreen, ctrlShiftEsc, winTab

    var reports: [KeyboardReport] {
        let modifiers: HIDModifiers
        let usage: UInt8
        switch self {
        case .ctrlAltDelete: modifiers = [.leftControl, .leftOption]; usage = 0x4C
        case .winL: modifiers = .leftCommand; usage = 0x0F
        case .altTab: modifiers = .leftOption; usage = 0x2B
        case .printScreen: modifiers = []; usage = 0x46
        case .ctrlShiftEsc: modifiers = [.leftControl, .leftShift]; usage = 0x29
        case .winTab: modifiers = .leftCommand; usage = 0x2B
        }
        let pressed = KeyboardReport(modifiers: modifiers.rawValue, keys: [usage])
        if modifiers.isEmpty { return [pressed, KeyboardReport()] }
        let held = KeyboardReport(modifiers: modifiers.rawValue)
        return [held, pressed, held, KeyboardReport()]
    }
}

struct InputState {
    // Apple virtual key code -> USB HID usage (keyboard page).
    static let usages: [UInt16: UInt8] = [
        0:4,1:22,2:7,3:9,4:11,5:10,6:29,7:27,8:6,9:25,10:100,11:5,
        12:20,13:26,14:8,15:21,16:28,17:23,18:30,19:31,20:32,21:33,22:35,23:34,
        24:46,25:38,26:36,27:45,28:37,29:39,30:48,31:18,32:24,33:47,34:12,
        35:19,36:40,37:15,38:13,39:52,40:14,41:51,42:49,43:54,44:56,45:17,
        46:16,47:55,48:43,49:44,50:53,51:42,53:41,64:108,65:99,67:85,69:87,71:83,
        75:84,76:88,78:86,79:109,80:110,81:103,82:98,83:89,84:90,85:91,86:92,87:93,88:94,
        89:95,90:111,91:96,92:97,96:62,97:63,98:64,99:60,100:65,101:66,103:68,105:104,
        106:107,107:105,109:67,110:101,111:69,113:106,114:73,115:74,116:75,117:76,118:61,
        119:77,120:59,121:78,122:58,123:80,124:79,125:81,126:82
    ]

    private(set) var keys: [UInt8] = []
    private(set) var physicalModifiers: HIDModifiers = []
    private var syntheticByKey: [UInt8: HIDModifiers] = [:]
    private var mouseModifiers: UInt8 = 0
    private var pendingCommandMask: UInt8 = 0
    private var commandHeldKeys: Set<UInt8> = []
    private var sentModifiers: HIDModifiers = []
    private var heldBeforeFocus: HIDModifiers = []
    private(set) var overflowCount = 0
    private(set) var duplicateKeyDownCount = 0
    private(set) var wheelFraction: Double = 0
    private var activationButtons: UInt8 = 0
    private(set) var buttons: UInt8 = 0

    var syntheticModifiers: HIDModifiers {
        syntheticByKey.values.reduce(into: HIDModifiers()) { $0.formUnion($1) }
    }

    var isActivationGesture: Bool { activationButtons != 0 }

    static func keyEquivalentDecision(keyCode: UInt16, modifiers: HIDModifiers) -> KeyEquivalentDecision {
        guard !modifiers.isDisjoint(with: .command), usages[keyCode] != nil else { return .passToAppKit }
        if modifiers.subtracting(.command).isEmpty {
            if keyCode == 9 { return .macPaste }
            if keyCode == 13 || keyCode == 12 { return .passToAppKit }
        }
        return .forwardToRemote
    }

    mutating func reset(heldModifiers: HIDModifiers = []) {
        keys.removeAll()
        physicalModifiers = []
        syntheticByKey.removeAll()
        mouseModifiers = 0
        pendingCommandMask = 0
        commandHeldKeys.removeAll()
        sentModifiers = []
        heldBeforeFocus = heldModifiers
        buttons = 0
        activationButtons = 0
        wheelFraction = 0
    }

    private var currentReport: KeyboardReport {
        KeyboardReport(modifiers: sentModifiers.rawValue, keys: keys)
    }

    private var effectiveModifiers: HIDModifiers {
        physicalModifiers.subtracting(HIDModifiers(rawValue: pendingCommandMask))
            .union(syntheticModifiers).union(HIDModifiers(rawValue: mouseModifiers))
    }

    mutating func discardPendingCommand() {
        guard pendingCommandMask != 0 else { return }
        let local = HIDModifiers(rawValue: pendingCommandMask)
        heldBeforeFocus.formUnion(local)
        physicalModifiers.subtract(local)
        pendingCommandMask = 0
    }

    private mutating func syncModifiers(_ modifiers: HIDModifiers, keysChanged: Bool = false) -> [KeyboardReport] {
        guard keysChanged || sentModifiers != modifiers else { return [] }
        sentModifiers = modifiers
        return [currentReport]
    }

    mutating func flagsChanged(_ modifiers: HIDModifiers, keyCode: UInt16? = nil) -> [KeyboardReport] {
        heldBeforeFocus.formIntersection(modifiers)
        guard heldBeforeFocus.isEmpty else { return [] }
        let commands = modifiers.intersection(.command)
        let releaseCommandKeys = commands.isEmpty && !commandHeldKeys.isEmpty
        var reports: [KeyboardReport] = []
        if commands.isEmpty {
            if pendingCommandMask != 0 && keys.isEmpty && buttons == 0 {
                // Only a Command released without a key, click or local action is a Win tap.
                reports += syncModifiers(HIDModifiers(rawValue: pendingCommandMask))
            }
            // AppKit can swallow keyUp for a key equivalent. Do not drop unrelated held keys.
            if releaseCommandKeys {
                keys.removeAll { commandHeldKeys.contains($0) }
                for key in commandHeldKeys { syntheticByKey[key] = nil }
                commandHeldKeys.removeAll()
            }
            pendingCommandMask = 0
        } else if modifiers == commands && buttons == 0 &&
                  sentModifiers.isDisjoint(with: .command) && keyCode != 57 {
            pendingCommandMask = commands.rawValue
        } else {
            pendingCommandMask = 0
        }
        physicalModifiers = modifiers
        let combined = effectiveModifiers
        if keyCode == 57 {
            guard keys.count < 6 else {
                overflowCount += 1
                return reports + syncModifiers(combined)
            }
            sentModifiers = combined
            return reports + [KeyboardReport(modifiers: sentModifiers.rawValue, keys: keys + [57]), currentReport]
        }
        // A lone Option may start a local window drag. Defer Alt until a
        // remote key or click needs it.
        if keys.isEmpty && combined.isSubset(of: .option) && sentModifiers.isDisjoint(with: .option) {
            return reports + syncModifiers([], keysChanged: releaseCommandKeys)
        }
        return reports + syncModifiers(combined, keysChanged: releaseCommandKeys)
    }

    mutating func keyDown(keyCode: UInt16, modifiers: HIDModifiers = [], isARepeat: Bool = false) -> [KeyboardReport] {
        heldBeforeFocus.formIntersection(modifiers)
        guard !isARepeat, heldBeforeFocus.isEmpty, let usage = Self.usages[keyCode] else { return [] }
        let chord = physicalModifiers.union(modifiers)
        if !chord.isDisjoint(with: .command),
           Self.keyEquivalentDecision(keyCode: keyCode, modifiers: chord) != .forwardToRemote {
            discardPendingCommand()
            return []
        }
        guard !keys.contains(usage) else {
            duplicateKeyDownCount += 1
            return []
        }
        guard keys.count < 6 else {
            overflowCount += 1
            return []
        }
        pendingCommandMask = 0
        let temporary = modifiers.subtracting(physicalModifiers)
        if !temporary.isEmpty { syntheticByKey[usage] = temporary }
        if !chord.isDisjoint(with: .command) { commandHeldKeys.insert(usage) }
        var reports = syncModifiers(effectiveModifiers)
        keys.append(usage)
        reports.append(currentReport)
        return reports
    }

    mutating func keyUp(keyCode: UInt16) -> [KeyboardReport] {
        guard let usage = Self.usages[keyCode], let index = keys.firstIndex(of: usage) else { return [] }
        keys.remove(at: index)
        commandHeldKeys.remove(usage)
        syntheticByKey[usage] = nil
        sentModifiers = effectiveModifiers
        return [currentReport]
    }

    /// Emit these reports before the corresponding mouse packet.
    mutating func synchronizeMouseModifiers(_ modifiers: HIDModifiers, localOptionDrag: Bool = false,
                                             wheel: Bool = false) -> [KeyboardReport] {
        heldBeforeFocus.formIntersection(modifiers)
        guard heldBeforeFocus.isEmpty, !localOptionDrag else { return [] }
        pendingCommandMask = 0
        let extra = modifiers.subtracting(physicalModifiers)
        if buttons != 0 && !wheel { mouseModifiers |= extra.rawValue }
        return syncModifiers(effectiveModifiers.union(extra))
    }

    /// Queue the restoring keyboard report *after* mouse-up or the final wheel packet.
    mutating func finishMouseModifiers() -> [KeyboardReport] {
        syncModifiers(effectiveModifiers)
    }

    /// Button values are HID bit masks. The app can gain focus during the down
    /// event, so remember the original activation decision until the matching up.
    mutating func beginMouseGesture(button: UInt8 = 1, windowActive: Bool) -> Bool {
        guard windowActive, !isActivationGesture else {
            activationButtons |= button
            return false
        }
        buttons |= button & 7
        return true
    }

    func shouldForwardDrag(button: UInt8 = 1) -> Bool {
        activationButtons & button == 0 && buttons & button != 0
    }

    mutating func endMouseGesture(button: UInt8 = 1) -> Bool {
        let forward = shouldForwardDrag(button: button)
        activationButtons &= ~button
        buttons &= ~button
        if buttons == 0 { mouseModifiers = 0 }
        return forward
    }

    mutating func scrollWheel(deltaY: Double, isPrecise: Bool = false, isDirectionInverted: Bool = false,
                              isMomentum: Bool = false, isGestureEnded: Bool = false) -> [Int8] {
        defer { if isGestureEnded { wheelFraction = 0 } }
        guard !isMomentum, deltaY.isFinite else { return [] }
        let delta = isDirectionInverted ? -deltaY : deltaY
        let total = wheelFraction + (isPrecise ? delta / 12 : delta)
        let integral = total.rounded(.towardZero)
        wheelFraction = total - integral
        var steps = Int(max(-508, min(508, integral)))
        var result: [Int8] = []
        while steps != 0 {
            let step = AbsoluteMouseReport.wheelStep(steps)
            result.append(step)
            steps -= Int(step)
        }
        return result
    }
}
