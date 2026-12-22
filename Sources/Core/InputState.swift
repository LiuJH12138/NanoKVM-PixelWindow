enum InputRoutingState: Equatable {
    case waitingForVideo, videoOffline(String), keyboardOffline(String), checkingKeyboard
    case waitingForTarget, sheetOpen, menuOpen, windowInactive, canvasUnfocused
    case resizeMode, typingText, pairingUnconfirmed, viewOnly, frozen, selectingRegion, forwarding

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
        case .viewOnly: return "仅查看模式，已锁定键鼠输入"
        case .frozen: return "画面已冻结，暂停转发"
        case .selectingRegion: return "框选画面识别文字中（Esc 取消）"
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

enum KeyboardMappingMode: String, CaseIterable {
    case standard
    case macFriendly
    case swapCommandControl

    var title: String {
        switch self {
        case .standard: return "标准映射（⌘ → Win，⌃ → Ctrl）"
        case .macFriendly: return "Mac 办公顺手（⌘C/X/A/S/Z/W 等 → Ctrl）"
        case .swapCommandControl: return "交换 ⌘ 与 ⌃（⌘ → Ctrl，⌃ → Win）"
        }
    }

    var shortTitle: String {
        switch self {
        case .standard: return "标准键位"
        case .macFriendly: return "Mac 顺手"
        case .swapCommandControl: return "⌘↔⌃"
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
    static let control: Self = [.leftControl, .rightControl]
    static let option: Self = [.leftOption, .rightOption]

    /// Swap Command and Control bits while preserving left/right handedness.
    var swappingCommandAndControl: Self {
        var result = subtracting([.command, .control])
        if contains(.leftCommand) { result.insert(.leftControl) }
        if contains(.rightCommand) { result.insert(.rightControl) }
        if contains(.leftControl) { result.insert(.leftCommand) }
        if contains(.rightControl) { result.insert(.rightCommand) }
        return result
    }

    /// Map Command bits to Control bits while preserving left/right handedness.
    var commandAsControl: Self {
        var result = subtracting(.command)
        if contains(.leftCommand) { result.insert(.leftControl) }
        if contains(.rightCommand) { result.insert(.rightControl) }
        return result
    }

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
    case winD, winE, winV, winShiftS, altF4, ctrlAltTab

    var title: String {
        switch self {
        case .ctrlAltDelete: return "Ctrl + Alt + Del"
        case .winL: return "Win + L（锁屏）"
        case .altTab: return "Alt + Tab（切换窗口）"
        case .printScreen: return "Print Screen"
        case .ctrlShiftEsc: return "Ctrl + Shift + Esc（任务管理器）"
        case .winTab: return "Win + Tab（任务视图）"
        case .winD: return "Win + D（显示桌面）"
        case .winE: return "Win + E（文件资源管理器）"
        case .winV: return "Win + V（Windows 剪贴板历史）"
        case .winShiftS: return "Win + Shift + S（Windows 截图）"
        case .altF4: return "Alt + F4（关闭当前窗口）"
        case .ctrlAltTab: return "Ctrl + Alt + Tab（固定窗口切换器）"
        }
    }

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
        case .winD: modifiers = .leftCommand; usage = 0x07
        case .winE: modifiers = .leftCommand; usage = 0x08
        case .winV: modifiers = .leftCommand; usage = 0x19
        case .winShiftS: modifiers = [.leftCommand, .leftShift]; usage = 0x16
        case .altF4: modifiers = .leftOption; usage = 0x3D
        case .ctrlAltTab: modifiers = [.leftControl, .leftOption]; usage = 0x2B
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

    // Common Mac editing/browser shortcuts mapped to Windows Ctrl in .macFriendly mode.
    // Excludes Win+D/E/Arrows so Windows desktop/explorer/tiling shortcuts still work.
    static let macFriendlyCtrlUsages: Set<UInt8> = [
        4,   // A
        5,   // B
        6,   // C
        9,   // F
        12,  // I
        14,  // K
        15,  // L
        17,  // N
        18,  // O
        19,  // P
        21,  // R
        22,  // S
        23,  // T
        24,  // U
        25,  // V
        26,  // W
        27,  // X
        28,  // Y
        29,  // Z
        30, 31, 32, 33, 34, 35, 36, 37, 38, 39, // 1..9, 0
        42,  // Backspace
        45, 46, // -, =
        47, 48, // [, ]
        56   // /
    ]

    var mappingMode: KeyboardMappingMode = .standard
    var cmdVPastesRemote: Bool = false

    private(set) var keys: [UInt8] = []
    private(set) var physicalModifiers: HIDModifiers = []
    private var syntheticByKey: [UInt8: HIDModifiers] = [:]
    private var mouseModifiers: UInt8 = 0
    // A modifier-only event cannot tell us whether the next shortcut needs Win or Ctrl.
    // Keep the last wire role through key-up, then resolve each new chord independently.
    private enum CommandRole { case pendingTap, pendingChord, windows, control }
    private var commandRole: CommandRole = .pendingTap
    private var commandHeldKeys: Set<UInt8> = []
    private var sentModifiers: HIDModifiers = []
    private var lastWireModifiers: HIDModifiers = []
    private var heldBeforeFocus: HIDModifiers = []
    private(set) var overflowCount = 0
    private(set) var duplicateKeyDownCount = 0
    private(set) var suppressedSoloCommandTapCount = 0
    private(set) var wheelFraction: Double = 0
    private var activationButtons: UInt8 = 0
    private(set) var buttons: UInt8 = 0

    var syntheticModifiers: HIDModifiers {
        syntheticByKey.values.reduce(into: HIDModifiers()) { $0.formUnion($1) }
    }

    var isActivationGesture: Bool { activationButtons != 0 }

    static func keyEquivalentDecision(keyCode: UInt16, modifiers: HIDModifiers,
                                      mode: KeyboardMappingMode = .standard,
                                      cmdVPastesRemote: Bool = false) -> KeyEquivalentDecision {
        guard !modifiers.isDisjoint(with: .command), usages[keyCode] != nil else { return .passToAppKit }
        if modifiers.subtracting(.command).isEmpty {
            if keyCode == 9 { return cmdVPastesRemote ? .forwardToRemote : .macPaste }
            if keyCode == 12 { return .passToAppKit }
            if keyCode == 13 { return mode == .standard ? .passToAppKit : .forwardToRemote }
        }
        return .forwardToRemote
    }

    mutating func reset(heldModifiers: HIDModifiers = []) {
        keys.removeAll()
        physicalModifiers = []
        syntheticByKey.removeAll()
        mouseModifiers = 0
        commandRole = .pendingTap
        commandHeldKeys.removeAll()
        sentModifiers = []
        lastWireModifiers = []
        heldBeforeFocus = heldModifiers
        buttons = 0
        activationButtons = 0
        wheelFraction = 0
    }

    private func role(for usage: UInt8, chord: HIDModifiers) -> CommandRole {
        if cmdVPastesRemote && usage == 25 && chord.subtracting(.command).isEmpty { return .control }
        if mappingMode == .macFriendly && chord.isDisjoint(with: .control) &&
            Self.macFriendlyCtrlUsages.contains(usage) { return .control }
        return .windows
    }

    private func mapToWire(_ modifiers: HIDModifiers) -> HIDModifiers {
        if mappingMode == .swapCommandControl { return modifiers.swappingCommandAndControl }
        return commandRole == .control ? modifiers.commandAsControl : modifiers
    }

    private var currentReport: KeyboardReport {
        KeyboardReport(modifiers: lastWireModifiers.rawValue, keys: keys)
    }

    private var deferringCommand: Bool { commandRole == .pendingTap || commandRole == .pendingChord }

    private var effectiveModifiers: HIDModifiers {
        let physical = deferringCommand ? physicalModifiers.subtracting(.command) : physicalModifiers
        return physical.union(syntheticModifiers).union(HIDModifiers(rawValue: mouseModifiers))
    }

    mutating func discardPendingCommand() {
        guard deferringCommand else { return }
        heldBeforeFocus.formUnion(physicalModifiers.intersection(.command))
        physicalModifiers.subtract(.command)
        commandRole = .pendingTap
    }

    private mutating func releaseCommandKeys() {
        keys.removeAll { commandHeldKeys.contains($0) }
        for key in commandHeldKeys { syntheticByKey[key] = nil }
        commandHeldKeys.removeAll()
    }

    private mutating func syncModifiers(_ modifiers: HIDModifiers, keysChanged: Bool = false) -> [KeyboardReport] {
        let wire = mapToWire(modifiers)
        guard keysChanged || sentModifiers != modifiers || lastWireModifiers != wire else { return [] }
        sentModifiers = modifiers
        lastWireModifiers = wire
        return [currentReport]
    }

    mutating func flagsChanged(_ modifiers: HIDModifiers, keyCode: UInt16? = nil,
                               allowSoloCommandTap: Bool = true) -> [KeyboardReport] {
        heldBeforeFocus.formIntersection(modifiers)
        guard heldBeforeFocus.isEmpty else { return [] }
        let commands = modifiers.intersection(.command)
        let releasedKeys = commands.isEmpty && !commandHeldKeys.isEmpty
        var reports: [KeyboardReport] = []
        if commands.isEmpty {
            if commandRole == .pendingTap, !physicalModifiers.isDisjoint(with: .command), keys.isEmpty, buttons == 0 {
                if allowSoloCommandTap {
                    reports += syncModifiers(physicalModifiers.intersection(.command))
                } else {
                    suppressedSoloCommandTapCount += 1
                }
            }
            if releasedKeys { releaseCommandKeys() }
            commandRole = .pendingTap
        } else if deferringCommand && (modifiers != commands || buttons != 0 || keyCode == 57) {
            // Releasing Shift before Command must not leave a standalone Win tap.
            let shiftOnly = modifiers.subtracting(commands).isSubset(of: [.leftShift, .rightShift])
            let deferChord = mappingMode == .macFriendly || (mappingMode == .standard && shiftOnly)
            commandRole = deferChord && buttons == 0 && keyCode != 57 ? .pendingChord : .windows
        }
        // Hardware flags become authoritative when a synthesized shortcut is
        // followed by a real left/right Command handoff.
        if !commands.isEmpty {
            for key in commandHeldKeys { syntheticByKey[key]?.subtract(.command) }
        }
        physicalModifiers = modifiers
        let combined = effectiveModifiers
        if keyCode == 57 {
            guard keys.count < 6 else {
                overflowCount += 1
                return reports + syncModifiers(combined)
            }
            sentModifiers = combined
            lastWireModifiers = mapToWire(combined)
            return reports + [KeyboardReport(modifiers: lastWireModifiers.rawValue, keys: keys + [57]), currentReport]
        }
        // A lone Option may start a local window drag. Defer Alt until a
        // remote key or click needs it.
        if keys.isEmpty && combined.isSubset(of: .option) && sentModifiers.isDisjoint(with: .option) {
            return reports + syncModifiers([], keysChanged: releasedKeys)
        }
        return reports + syncModifiers(combined, keysChanged: releasedKeys)
    }

    mutating func keyDown(keyCode: UInt16, modifiers: HIDModifiers = [], isARepeat: Bool = false) -> [KeyboardReport] {
        heldBeforeFocus.formIntersection(modifiers)
        guard !isARepeat, heldBeforeFocus.isEmpty, let usage = Self.usages[keyCode] else { return [] }
        let chord = physicalModifiers.union(modifiers)
        if !chord.isDisjoint(with: .command),
           Self.keyEquivalentDecision(keyCode: keyCode, modifiers: chord,
                                      mode: mappingMode, cmdVPastesRemote: cmdVPastesRemote) != .forwardToRemote {
            discardPendingCommand()
            return []
        }
        let usesCommand = !chord.isDisjoint(with: .command)
        let next = usesCommand ? role(for: usage, chord: chord) : .pendingTap
        // Command owns one key equivalent at a time. If AppKit lost its keyUp,
        // end that equivalent before sending a new one, even for Ctrl+C → Ctrl+Z.
        // Preserve ordinary 6KRO and unrelated keys already held before Command.
        var reports: [KeyboardReport] = []
        if !commandHeldKeys.isEmpty {
            releaseCommandKeys()
            reports += syncModifiers(effectiveModifiers, keysChanged: true)
            if !usesCommand { commandRole = .pendingTap }
        }
        guard !keys.contains(usage) else {
            duplicateKeyDownCount += 1
            return reports
        }
        guard keys.count < 6 else {
            overflowCount += 1
            return reports
        }
        let temporary = modifiers.subtracting(physicalModifiers)
        if !temporary.isEmpty { syntheticByKey[usage] = temporary }
        if usesCommand {
            commandRole = next
            commandHeldKeys.insert(usage)
        }
        reports += syncModifiers(effectiveModifiers)
        keys.append(usage)
        reports.append(currentReport)
        return reports
    }

    mutating func keyUp(keyCode: UInt16) -> [KeyboardReport] {
        guard let usage = Self.usages[keyCode], let index = keys.firstIndex(of: usage) else { return [] }
        keys.remove(at: index)
        commandHeldKeys.remove(usage)
        syntheticByKey[usage] = nil
        if effectiveModifiers.isDisjoint(with: .command) && physicalModifiers.isDisjoint(with: .command) {
            commandRole = .pendingTap
        }
        return syncModifiers(effectiveModifiers, keysChanged: true)
    }

    /// Emit these reports before the corresponding mouse packet.
    mutating func synchronizeMouseModifiers(_ modifiers: HIDModifiers, localOptionDrag: Bool = false,
                                             wheel: Bool = false) -> [KeyboardReport] {
        heldBeforeFocus.formIntersection(modifiers)
        guard heldBeforeFocus.isEmpty, !localOptionDrag else { return [] }
        // A click starts its own shortcut. Never carry an editing Ctrl into Win+click.
        let chord = physicalModifiers.union(modifiers)
        let retire = !commandHeldKeys.isEmpty && (commandRole == .control || chord.isDisjoint(with: .command))
        if retire { releaseCommandKeys() }
        commandRole = chord.isDisjoint(with: .command) ? .pendingTap : .windows
        let extra = modifiers.subtracting(physicalModifiers)
        if buttons != 0 && !wheel { mouseModifiers |= extra.rawValue }
        return syncModifiers(effectiveModifiers.union(extra), keysChanged: retire)
    }

    /// Queue the restoring keyboard report *after* mouse-up or the final wheel packet.
    mutating func finishMouseModifiers() -> [KeyboardReport] {
        if effectiveModifiers.isDisjoint(with: .command) { commandRole = .pendingTap }
        return syncModifiers(effectiveModifiers)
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
