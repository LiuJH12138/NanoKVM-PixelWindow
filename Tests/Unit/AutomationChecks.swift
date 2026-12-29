import AppKit
import Darwin
import Foundation

enum AutomationChecks {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    private static func check(_ condition: Bool, _ message: String, line: Int = #line) throws {
        if !condition { throw Failure(description: "AutomationChecks:\(line) \(message)") }
    }

    private static func protocolAndKeyMapping() throws {
        // Verify `equal` ALWAYS resolves to unshifted HID usage 46 (never `+`).
        let eq = AutomationProtocol.resolveKey("equal")
        try check(eq?.usage == 46 && eq?.shift == false, "equal resolved wrong: \(String(describing: eq))")
        let eqChar = AutomationProtocol.resolveKey("=")
        try check(eqChar?.usage == 46 && eqChar?.shift == false, "= resolved wrong")
        let plus = AutomationProtocol.resolveKey("+")
        try check(plus?.usage == 46 && plus?.shift == true, "+ resolved wrong")

        let eqReports = AutomationProtocol.buildKeyChordReports(key: "equal", modifiers: [])
        try check(eqReports == [KeyboardReport(modifiers: 0, keys: [46]), KeyboardReport()],
                  "equal chord leaked shift: \(String(describing: eqReports))")
        let shiftEq = AutomationProtocol.buildKeyChordReports(key: "equal", modifiers: ["shift"])
        try check(shiftEq == [
            KeyboardReport(modifiers: HIDModifiers.leftShift.rawValue),
            KeyboardReport(modifiers: HIDModifiers.leftShift.rawValue, keys: [46]),
            KeyboardReport(modifiers: HIDModifiers.leftShift.rawValue),
            KeyboardReport()
        ], "shift+equal chord wrong")
        let ctrlA = AutomationProtocol.buildKeyChordReports(key: "a", modifiers: ["ctrl"])
        try check(ctrlA?.count == 4 && ctrlA?[1] == KeyboardReport(modifiers: HIDModifiers.leftControl.rawValue, keys: [4]),
                  "ctrl+a chord wrong")
        try check(AutomationProtocol.buildKeyChordReports(key: "invalid_key_xyz", modifiers: []) == nil,
                  "invalid key accepted")
        try check(AutomationProtocol.buildKeyChordReports(key: "a", modifiers: ["bogus"]) == nil,
                  "invalid modifier accepted")

        // P0-4: Standalone safe modifier tap (e.g. Left Shift for Windows IME toggle).
        let soloShift = try AutomationProtocol.validateKeyChord(key: "shift", modifiers: []).get()
        try check(soloShift == [KeyboardReport(modifiers: HIDModifiers.leftShift.rawValue), KeyboardReport()],
                  "solo shift tap wrong: \(soloShift)")
        let soloRShift = try AutomationProtocol.validateKeyChord(key: "rshift", modifiers: []).get()
        try check(soloRShift == [KeyboardReport(modifiers: HIDModifiers.rightShift.rawValue), KeyboardReport()],
                  "solo rshift tap wrong: \(soloRShift)")
        let soloCtrl = try AutomationProtocol.validateKeyChord(key: "ctrl", modifiers: []).get()
        try check(soloCtrl == [KeyboardReport(modifiers: HIDModifiers.leftControl.rawValue), KeyboardReport()],
                  "solo ctrl tap wrong: \(soloCtrl)")
        let altShiftMod = try AutomationProtocol.validateKeyChord(key: "shift", modifiers: ["alt"]).get()
        try check(altShiftMod == [
            KeyboardReport(modifiers: HIDModifiers.leftOption.rawValue),
            KeyboardReport(modifiers: HIDModifiers([.leftOption, .leftShift]).rawValue),
            KeyboardReport(modifiers: HIDModifiers.leftOption.rawValue),
            KeyboardReport()
        ], "alt+shift modifier chord wrong: \(altShiftMod)")

        // Solo Win/Command MUST remain blocked to avoid Start Menu popups.
        for blockedWin in ["win", "cmd", "command", "super", "lwin", "rwin"] {
            if case .success = AutomationProtocol.validateKeyChord(key: blockedWin, modifiers: []) {
                throw Failure(description: "solo Win/Command key was not blocked: \(blockedWin)")
            }
        }

        // All 12 special combos + 4 extended CLI combos reachable.
        let names = ["ctrl-alt-del", "win-l", "alt-tab", "print-screen", "ctrl-shift-esc",
                     "win-tab", "win-d", "win-e", "win-v", "win-shift-s", "alt-f4", "ctrl-alt-tab"]
        for name in names {
            try check(AutomationProtocol.specialCombo(named: name) != nil, "missing combo \(name)")
            try check(AutomationProtocol.comboReports(named: name)?.last == KeyboardReport(), "combo \(name) not neutral")
        }
        for extName in ["win-space", "ctrl-space", "alt-shift", "win-r"] {
            let rep = AutomationProtocol.comboReports(named: extName)
            try check(rep != nil && rep?.count == 4 && rep?.last == KeyboardReport(),
                      "extended combo \(extName) wrong: \(String(describing: rep))")
        }
        try check(AutomationProtocol.specialCombo(named: "nope") == nil, "invalid combo accepted")
        try check(AutomationProtocol.comboReports(named: "nope") == nil, "invalid extended combo accepted")

        // Region bounds validation (normalized & pixel).
        try check(AutomationRegion(x: 0.1, y: 0.2, width: 0.5, height: 0.3).cgRect != nil, "valid region rejected")
        try check(AutomationRegion(x: -0.1, y: 0, width: 0.5, height: 0.5).cgRect == nil, "negative region accepted")
        try check(AutomationRegion(x: 0.8, y: 0, width: 0.5, height: 0.5).cgRect == nil, "overflow region accepted")
        try check(AutomationRegion(x: 0, y: 0, width: 0, height: 0.5).cgRect == nil, "empty region accepted")

        // P1-1: Auto-detect normalized vs pixel region and explicit pixel resolution.
        let autoNorm = AutomationRegion.parse("0.25,0.5,0.5,0.25")
        try check(autoNorm?.pixelSpace == nil && autoNorm?.cgRect == CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.25),
                  "auto norm region failed")
        let autoPx = AutomationRegion.parse("480,540,960,270")
        try check(autoPx?.pixelSpace == true, "auto pixel region not flagged pixelSpace")
        let resolvedPx = try autoPx!.resolveNormalizedRect(videoWidth: 1920, videoHeight: 1080).get()
        try check(resolvedPx == CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.25),
                  "resolved pixel region wrong: \(resolvedPx)")
        let forcedPx = AutomationRegion.parse("0,0,1,1", forcePixels: true)
        try check(forcedPx?.pixelSpace == true, "forced pixel region failed")
        if case .success = AutomationRegion(x: 1500, y: 0, width: 500, height: 100, pixelSpace: true)
            .resolveNormalizedRect(videoWidth: 1920, videoHeight: 1080) {
            throw Failure(description: "out-of-bounds pixel region accepted")
        }
    }

    private static func coordinateMappingAndValidation() throws {
        // Raw pixel coordinates (1920x1080) -> CH9329 0..4095.
        let origin = try AutomationProtocol.resolveMouseCoordinate(x: 0, y: 0, normalized: false, videoWidth: 1920, videoHeight: 1080).get()
        try check(origin.hidX == 0 && origin.hidY == 0, "origin pixel wrong: \(origin)")

        let center = try AutomationProtocol.resolveMouseCoordinate(x: 960, y: 540, normalized: false, videoWidth: 1920, videoHeight: 1080).get()
        try check(center.hidX == 2048 && center.hidY == 2048, "center pixel wrong: \(center)")

        let maxPixel = try AutomationProtocol.resolveMouseCoordinate(x: 1919, y: 1079, normalized: false, videoWidth: 1920, videoHeight: 1080).get()
        try check(maxPixel.hidX == 4093 && maxPixel.hidY == 4091, "max pixel wrong: \(maxPixel)")

        let ptrPx = AutomationProtocol.pixelPoint(for: AbsoluteMouseReport(x: 2048, y: 2048), videoWidth: 1920, videoHeight: 1080)
        try check(ptrPx == AutomationPixelPoint(x: 960, y: 540), "pixelPoint inverse wrong: \(String(describing: ptrPx))")

        // Pixel out-of-bounds and invalid dimensions rejected.
        for (x, y, w, h) in [
            (-1.0, 0.0, 1920, 1080),
            (0.0, -0.1, 1920, 1080),
            (1920.0, 0.0, 1920, 1080),
            (0.0, 1080.0, 1920, 1080),
            (Double.nan, 0.0, 1920, 1080),
            (Double.infinity, 0.0, 1920, 1080),
            (100.0, 100.0, 0, 1080),
            (100.0, 100.0, 1920, 0)
        ] {
            let res = AutomationProtocol.resolveMouseCoordinate(x: x, y: y, normalized: false, videoWidth: w, videoHeight: h)
            if case .success = res { throw Failure(description: "accepted invalid pixel (\(x), \(y)) for \(w)x\(h)") }
        }

        // Normalized 0..1 coordinates -> CH9329 0..4095.
        let n0 = try AutomationProtocol.resolveMouseCoordinate(x: 0, y: 0, normalized: true, videoWidth: 1920, videoHeight: 1080).get()
        let nHalf = try AutomationProtocol.resolveMouseCoordinate(x: 0.5, y: 0.5, normalized: true, videoWidth: 1920, videoHeight: 1080).get()
        let n1 = try AutomationProtocol.resolveMouseCoordinate(x: 1, y: 1, normalized: true, videoWidth: 1920, videoHeight: 1080).get()
        try check(n0.hidX == 0 && n0.hidY == 0, "norm 0 wrong")
        try check(nHalf.hidX == 2048 && nHalf.hidY == 2048, "norm 0.5 wrong")
        try check(n1.hidX == 4095 && n1.hidY == 4095, "norm 1 wrong")

        for (x, y) in [(-0.001, 0.5), (1.001, 0.5), (0.5, -0.1), (0.5, 1.1), (Double.nan, 0.5)] {
            let res = AutomationProtocol.resolveMouseCoordinate(x: x, y: y, normalized: true, videoWidth: 1920, videoHeight: 1080)
            if case .success = res { throw Failure(description: "accepted invalid norm (\(x), \(y))") }
        }
    }

    private static func mouseHIDFrameSequences() throws {
        let pt = try AutomationProtocol.resolveMouseCoordinate(x: 960, y: 540, normalized: false, videoWidth: 1920, videoHeight: 1080).get()

        // Move.
        let moveSteps = AutomationProtocol.buildMoveSteps(to: pt)
        try check(moveSteps == [.mouse(AbsoluteMouseReport(x: 2048, y: 2048, buttons: 0), motion: true)],
                  "move steps wrong: \(moveSteps)")

        // Left / right / middle clicks and multi-click counts.
        for (btn, mask) in [(AutomationMouseButton.left, UInt8(1)), (.right, 2), (.middle, 4)] {
            let steps = try AutomationProtocol.buildClickSteps(at: pt, button: btn, count: 1).get()
            let mouseReports = steps.compactMap { step -> AbsoluteMouseReport? in
                if case .mouse(let r, _) = step { return r }
                return nil
            }
            try check(mouseReports == [
                AbsoluteMouseReport(x: 2048, y: 2048, buttons: 0),
                AbsoluteMouseReport(x: 2048, y: 2048, buttons: mask),
                AbsoluteMouseReport(x: 2048, y: 2048, buttons: 0)
            ], "single \(btn) click sequence wrong: \(mouseReports)")
        }

        let triple = try AutomationProtocol.buildClickSteps(at: pt, button: .left, count: 3).get()
        let tripleButtons = triple.compactMap { step -> UInt8? in
            if case .mouse(let r, _) = step { return r.buttons }
            return nil
        }
        try check(tripleButtons == [0, 1, 0, 1, 0, 1, 0], "triple click buttons wrong: \(tripleButtons)")

        // Click with ctrl+shift modifiers wraps clicks and releases modifiers cleanly.
        let mods = try AutomationProtocol.parseMouseModifiers(["ctrl", "shift"]).get()
        try check(mods == [.leftControl, .leftShift], "mouse modifiers wrong")
        let modClick = try AutomationProtocol.buildClickSteps(at: pt, button: .left, count: 1, modifiers: mods).get()
        try check(modClick.first == .keyboard(KeyboardReport(modifiers: mods.rawValue)), "missing modifier down")
        try check(modClick.last == .keyboard(KeyboardReport()), "missing modifier release")

        // Win/Command modifiers strictly forbidden on mouse clicks.
        for forbidden in [["win"], ["cmd"], ["command"], ["super"], ["ctrl", "win"], ["rwin"]] {
            if case .success = AutomationProtocol.parseMouseModifiers(forbidden) {
                throw Failure(description: "accepted Win/Command modifier on click: \(forbidden)")
            }
        }
        if case .success = AutomationProtocol.buildClickSteps(at: pt, button: .left, count: 1, modifiers: .leftCommand) {
            throw Failure(description: "buildClickSteps accepted leftCommand")
        }
        if case .success = AutomationProtocol.buildClickSteps(at: pt, button: .left, count: 4) {
            throw Failure(description: "buildClickSteps accepted count 4")
        }

        // Drag interpolation, timing, button validation, and clean release.
        let fromPt = try AutomationProtocol.resolveMouseCoordinate(x: 0, y: 0, normalized: true, videoWidth: 1920, videoHeight: 1080).get()
        let toPt = try AutomationProtocol.resolveMouseCoordinate(x: 1, y: 0.5, normalized: true, videoWidth: 1920, videoHeight: 1080).get()
        let dragSteps = try AutomationProtocol.buildDragSteps(from: fromPt, to: toPt, button: .right, steps: 4, durationMs: 200).get()
        let dragMouse = dragSteps.compactMap { step -> (AbsoluteMouseReport, Bool)? in
            if case .mouse(let r, let motion) = step { return (r, motion) }
            return nil
        }
        try check(dragMouse.count == 7, "drag mouse packet count wrong: \(dragMouse.count)")
        try check(dragMouse[0].0 == AbsoluteMouseReport(x: 0, y: 0, buttons: 0), "drag must move to start released")
        try check(dragMouse[1].0 == AbsoluteMouseReport(x: 0, y: 0, buttons: 2), "drag must press at start")
        try check(dragMouse[5] == (AbsoluteMouseReport(x: 4095, y: 2048, buttons: 2), false), "drag final step must be non-coalescable at target")
        try check(dragMouse[6].0 == AbsoluteMouseReport(x: 4095, y: 2048, buttons: 0), "drag must release at target")
        let totalDragStepDelay = dragSteps.dropFirst(4).dropLast(2).reduce(0) { sum, step in
            if case .delayMs(let ms) = step { return sum + ms }
            return sum
        }
        try check(totalDragStepDelay == 200, "drag interpolation delay drift: \(totalDragStepDelay)")
        if case .success = AutomationProtocol.buildDragSteps(from: fromPt, to: toPt, button: .middle, steps: 4, durationMs: 100) {
            throw Failure(description: "drag accepted middle button")
        }

        // Scroll positive/negative, chunking, repeat, and moveFirst.
        let scrollDown = try AutomationProtocol.buildScrollSteps(at: pt, moveFirst: true, delta: -200, repeatCount: 2).get()
        let wheelPackets = scrollDown.compactMap { step -> Int8? in
            if case .mouse(let r, _) = step, r.wheel != 0 { return r.wheel }
            return nil
        }
        try check(wheelPackets == [-127, -73, -127, -73], "scroll chunking/repeat wrong: \(wheelPackets)")
        try check(scrollDown.first == .mouse(AbsoluteMouseReport(x: 2048, y: 2048, buttons: 0), motion: false),
                  "scroll moveFirst missing")
        let scrollUpNoMove = try AutomationProtocol.buildScrollSteps(at: pt, moveFirst: false, delta: 3, repeatCount: 1).get()
        try check(scrollUpNoMove == [.mouse(AbsoluteMouseReport(x: 2048, y: 2048, buttons: 0, wheel: 3), motion: false)],
                  "scroll without move wrong: \(scrollUpNoMove)")
        if case .success = AutomationProtocol.buildScrollSteps(at: pt, moveFirst: false, delta: 0, repeatCount: 1) {
            throw Failure(description: "scroll accepted delta 0")
        }
    }

    private static func visionBoundingBoxConversion() throws {
        // Full-frame 1920x1080: Apple Vision bottom-left -> top-left flip.
        let topLeft = AutomationProtocol.convertVisionBox(
            text: "TopBar",
            visionBox: CGRect(x: 0.0, y: 0.9, width: 0.5, height: 0.1),
            fullWidth: 1920, fullHeight: 1080
        )
        try check(topLeft.x == 0.0 && topLeft.y == 0.0 && topLeft.width == 0.5 && topLeft.height == 0.1,
                  "top-left norm wrong: \(topLeft)")
        try check(topLeft.px == 0 && topLeft.py == 0 && topLeft.pwidth == 960 && topLeft.pheight == 108 &&
                  topLeft.cx == 480 && topLeft.cy == 54, "top-left pixel wrong: \(topLeft)")

        let bottomRight = AutomationProtocol.convertVisionBox(
            text: "StatusBar",
            visionBox: CGRect(x: 0.5, y: 0.0, width: 0.5, height: 0.1),
            fullWidth: 1920, fullHeight: 1080
        )
        try check(bottomRight.x == 0.5 && bottomRight.y == 0.9 &&
                  bottomRight.px == 960 && bottomRight.py == 972 &&
                  bottomRight.cx == 1440 && bottomRight.cy == 1026,
                  "bottom-right wrong: \(bottomRight)")

        // With --region (0.25, 0.5, 0.5, 0.5) -> cropPixelRect (480, 540, 960, 540), restored to full frame.
        let cropRect = ScreenTools.cropPixelRect(
            imageWidth: 1920, imageHeight: 1080,
            normalizedRect: CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.5)
        )
        try check(cropRect == CGRect(x: 480, y: 540, width: 960, height: 540), "cropPixelRect wrong: \(String(describing: cropRect))")

        let restored = AutomationProtocol.convertVisionBox(
            text: "Confirm",
            visionBox: CGRect(x: 0.1, y: 0.2, width: 0.4, height: 0.1),
            fullWidth: 1920, fullHeight: 1080,
            cropPixelRect: cropRect
        )
        try check(restored.x == 0.3 && restored.y == 0.85 && restored.width == 0.2 && restored.height == 0.05,
                  "restored norm wrong: \(restored)")
        try check(restored.px == 576 && restored.py == 918 && restored.pwidth == 384 && restored.pheight == 54 &&
                  restored.cx == 768 && restored.cy == 945,
                  "restored pixel wrong: \(restored)")

        // Round-trip: clicking (cx, cy) from ocr --boxes lands on exact box center.
        let clickTarget = try AutomationProtocol.resolveMouseCoordinate(
            x: Double(restored.cx), y: Double(restored.cy),
            normalized: false, videoWidth: 1920, videoHeight: 1080
        ).get()
        try check(abs(clickTarget.normX - (restored.x + restored.width / 2)) < 0.001 &&
                  abs(clickTarget.normY - (restored.y + restored.height / 2)) < 0.001,
                  "ocr->click round-trip drifted: \(clickTarget) vs \(restored)")

        // P2-1: Unmapping padded Vision bounding box back to unpadded crop space.
        let content = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        let unmapped = ScreenTools.unmapPaddedVisionBox(CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.4), contentRectNormalized: content)
        try check(abs(unmapped.minX - 0.0) < 1e-6 && abs(unmapped.minY - 0.5) < 1e-6 &&
                  abs(unmapped.width - 0.5) < 1e-6 && abs(unmapped.height - 0.5) < 1e-6,
                  "unmapPaddedVisionBox wrong: \(unmapped)")

        // assembleOCRResult preserves reading order and separate clickable boxes on same row.
        let detailed = ScreenTools.assembleOCRResult([
            ("取消", CGRect(x: 0.6, y: 0.2, width: 0.1, height: 0.05)),
            ("标题", CGRect(x: 0.1, y: 0.8, width: 0.2, height: 0.06)),
            ("确定", CGRect(x: 0.3, y: 0.2, width: 0.1, height: 0.05))
        ], imageWidth: 1920, imageHeight: 1080)
        try check(detailed.lines == ["标题", "确定 取消"], "assembled lines wrong: \(detailed.lines)")
        try check(detailed.items.map(\.text) == ["标题", "确定", "取消"], "item reading order wrong: \(detailed.items)")
        try check(detailed.items[1].cx < detailed.items[2].cx, "same-row items must keep distinct click centers")
    }

    private static func altGBKAndFastTextTyper() throws {
        // P1-5: GBK / CP936 decimal encoding & Keypad HID sequences.
        let zhong = TextTyper.gbkCodePoint(for: "中".unicodeScalars.first!)
        try check(zhong == 0xD6D0 && zhong == 54992, "GBK code for 中 wrong: \(String(describing: zhong))")
        let usages = TextTyper.keypadUsages(forDecimal: 54992)
        try check(usages == [93, 92, 97, 97, 90], "Keypad usages for 54992 wrong: \(usages)")

        let comma = TextTyper.gbkCodePoint(for: "，".unicodeScalars.first!)
        try check(comma == 0xA3AC && comma == 41900, "GBK code for ， wrong: \(String(describing: comma))")

        // Emoji outside CP936 must be rejected with clear position.
        let emojiIssue = TextTyper.validate("你好😀", allowMultiline: false, mode: .altGBK)
        try check(emojiIssue?.position == 3, "emoji position wrong: \(String(describing: emojiIssue))")
        try check(TextTyper.validate("你好", allowMultiline: false, mode: .ascii) != nil,
                  "default ASCII mode must still reject Chinese")

        // Mixed ASCII + Chinese report sequence.
        var mixed = try TextTyper("a中1", allowMultiline: false, coalesceShift: true, mode: .altGBK)
        try check(mixed.containsAltGBK && mixed.progress.totalCount == 3, "mixed alt-gbk metadata wrong")
        var reports: [KeyboardReport] = []
        var seq: UInt64 = 1
        while let r = mixed.nextReport(sequence: seq) {
            reports.append(r)
            mixed.acknowledge(sequence: seq)
            seq += 1
        }
        try check(mixed.isFinished && mixed.progress.confirmedCount == 3, "mixed alt-gbk did not complete")
        let alt = HIDModifiers.leftOption.rawValue
        let expectedReports: [KeyboardReport] = [
            // 'a'
            KeyboardReport(modifiers: 0, keys: [4]),
            KeyboardReport(),
            // '中' (54992 -> keypad 93, 92, 97, 97, 90)
            KeyboardReport(modifiers: alt),
            KeyboardReport(modifiers: alt, keys: [93]), KeyboardReport(modifiers: alt),
            KeyboardReport(modifiers: alt, keys: [92]), KeyboardReport(modifiers: alt),
            KeyboardReport(modifiers: alt, keys: [97]), KeyboardReport(modifiers: alt),
            KeyboardReport(modifiers: alt, keys: [97]), KeyboardReport(modifiers: alt),
            KeyboardReport(modifiers: alt, keys: [90]), KeyboardReport(modifiers: alt),
            KeyboardReport(),
            // '1'
            KeyboardReport(modifiers: 0, keys: [30]),
            KeyboardReport()
        ]
        try check(reports == expectedReports, "mixed alt-gbk HID sequence mismatch: \(reports)")

        // P1-4: Consecutive shifted ASCII coalescing ("AB" keeps Shift held between A and B, releases at end).
        var shifted = try TextTyper("AB", allowMultiline: false, coalesceShift: true, mode: .ascii)
        var shiftReports: [KeyboardReport] = []
        seq = 1
        while let r = shifted.nextReport(sequence: seq) {
            shiftReports.append(r)
            shifted.acknowledge(sequence: seq)
            seq += 1
        }
        let s = HIDModifiers.leftShift.rawValue
        try check(shiftReports == [
            KeyboardReport(modifiers: s),
            KeyboardReport(modifiers: s, keys: [4]),
            KeyboardReport(modifiers: s),
            KeyboardReport(modifiers: s, keys: [5]),
            KeyboardReport()
        ], "coalesced shift sequence wrong: \(shiftReports)")

        // P1-5 fallback: macOS native CFStringTransform Pinyin conversion for non-CP936 Windows hosts with Chinese IME.
        let py = try TextTyper.pinyinSequence(for: "你好，世界！", commit: .space).get()
        try check(py == "nihao ,shijie !", "pinyin sequence wrong: \(py)")
        let pyNone = try TextTyper.pinyinSequence(for: "测试123", commit: .none).get()
        try check(pyNone == "ceshi123", "pinyin none commit wrong: \(pyNone)")
        if case .success = TextTyper.pinyinSequence(for: "测试😀", commit: .space) {
            throw Failure(description: "pinyin accepted emoji")
        }
    }

    private static func cliArgumentParsingAndPostObservation() throws {
        // Mouse commands & aliases.
        guard case .request(let moveReq, _, _, let moveCompact) = AutomationCLIParser.parse(["move", "--x", "120", "--y", "340", "--quiet"]) else {
            throw Failure(description: "move parse failed")
        }
        try check(moveReq.command == "move" && moveReq.x == 120 && moveReq.y == 340 && moveCompact,
                  "move req wrong: \(moveReq)")

        guard case .request(let dblReq, _, _, _) = AutomationCLIParser.parse([
            "double-click", "--x", "0.5", "--y", "0.25", "--norm", "--modifiers", "ctrl,shift",
            "--after-ocr", "--boxes", "--level", "fast", "--after-region", "0.1,0.1,0.8,0.8"
        ]) else { throw Failure(description: "double-click parse failed") }
        try check(dblReq.command == "double-click" && dblReq.count == 2 && dblReq.normalized == true &&
                  dblReq.modifiers == ["ctrl", "shift"] && dblReq.afterOCR == true && dblReq.includeBoxes == true &&
                  dblReq.ocrLevel == "fast" &&
                  dblReq.afterRegion == AutomationRegion(x: 0.1, y: 0.1, width: 0.8, height: 0.8),
                  "double-click req wrong: \(dblReq)")
        let dblObs = try AutomationProtocol.resolvePostObservation(for: dblReq).get()
        try check(dblObs.delayMs == 150 && dblObs.runOCR && dblObs.includeBoxes && dblObs.ocrLevel == .fast,
                  "default after-delay-ms/level wrong: \(dblObs)")

        guard case .request(let rclickReq, _, _, _) = AutomationCLIParser.parse([
            "right-click", "--x", "500", "--y", "300", "--after-delay-ms", "0",
            "--after-screenshot", "/tmp/after.jpg", "--max-dim", "960", "--format", "jpeg", "--quality", "0.8"
        ]) else { throw Failure(description: "right-click parse failed") }
        try check(rclickReq.button == "right" && rclickReq.afterDelayMs == 0 && rclickReq.maxDim == 960 &&
                  rclickReq.imageFormat == "jpeg" && rclickReq.imageQuality == 0.8,
                  "right-click req wrong: \(rclickReq)")
        let rclickObs = try AutomationProtocol.resolvePostObservation(for: rclickReq).get()
        try check(rclickObs.delayMs == 0 && rclickObs.maxDim == 960 && rclickObs.imageFormat == .jpeg,
                  "right-click obs wrong: \(rclickObs)")

        guard case .request(let dragReq, _, let dragTimeout, _) = AutomationCLIParser.parse([
            "drag", "--from-x", "10", "--from-y", "20", "--to-x", "300", "--to-y", "400",
            "--button", "left", "--steps", "12", "--duration-ms", "2000",
            "--after-delay-ms", "500", "--after-screenshot", "/tmp/d.png", "--after-ocr"
        ]) else { throw Failure(description: "drag parse failed") }
        try check(dragReq.steps == 12 && dragReq.durationMs == 2000 && dragTimeout >= 60,
                  "drag req/timeout wrong: \(dragReq) timeout=\(dragTimeout)")

        // Negative delta must parse cleanly (not mistaken for an unknown flag).
        guard case .request(let scrollReq, _, _, _) = AutomationCLIParser.parse([
            "scroll", "--delta", "-5", "--repeat", "3"
        ]) else { throw Failure(description: "scroll negative delta parse failed") }
        try check(scrollReq.delta == -5 && scrollReq.repeatCount == 3 && scrollReq.x == nil && scrollReq.y == nil,
                  "scroll req wrong: \(scrollReq)")

        // Screenshot aliases (-o, --output, positional) + pixel region + compression.
        guard case .request(let shot1, _, _, _) = AutomationCLIParser.parse([
            "screenshot", "-o", "/tmp/a.jpg", "--region", "100,200,400,300", "--max-dim", "640", "--format", "jpg", "--quality", "0.75"
        ]) else { throw Failure(description: "screenshot -o parse failed") }
        try check(shot1.outputPath == "/tmp/a.jpg" && shot1.region?.pixelSpace == true &&
                  shot1.maxDim == 640 && shot1.imageFormat == "jpeg", "shot1 wrong: \(shot1)")

        guard case .request(let shot2, _, _, _) = AutomationCLIParser.parse([
            "screenshot", "/tmp/pos.png", "--region-px", "0,0,960,540"
        ]) else { throw Failure(description: "screenshot positional parse failed") }
        try check(shot2.outputPath == "/tmp/pos.png" && shot2.region?.pixelSpace == true, "shot2 wrong: \(shot2)")

        // type-text --unicode / --mode alt-gbk & type-pinyin.
        guard case .request(let uniReq, _, _, _) = AutomationCLIParser.parse([
            "type-text", "--unicode", "--wait", "--text", "中文测试"
        ]) else { throw Failure(description: "type-text --unicode parse failed") }
        try check(uniReq.typingMode == "alt-gbk" && uniReq.wait == true, "unicode req wrong: \(uniReq)")

        guard case .request(let pyReq, _, _, _) = AutomationCLIParser.parse([
            "type-pinyin", "--commit", "space", "--wait", "--text", "你好世界"
        ]) else { throw Failure(description: "type-pinyin parse failed") }
        try check(pyReq.command == "type-pinyin" && pyReq.pinyinCommit == "space" && pyReq.wait == true, "pinyin req wrong: \(pyReq)")

        // wait-ready, wait-change, wait-stable, batch/run, usb-*, install-cli.
        guard case .request(let wrReq, _, _, _) = AutomationCLIParser.parse([
            "wait-ready", "--timeout-ms", "8000"
        ]) else { throw Failure(description: "wait-ready parse failed") }
        try check(wrReq.command == "wait-ready" && wrReq.timeoutMs == 8000, "wait-ready wrong")

        guard case .request(let wcReq, _, _, _) = AutomationCLIParser.parse([
            "wait-change", "--region-px", "10,20,300,200", "--timeout-ms", "4000", "--poll-ms", "100",
            "--after-screenshot", "/tmp/changed.png"
        ]) else { throw Failure(description: "wait-change parse failed") }
        try check(wcReq.command == "wait-change" && wcReq.region?.pixelSpace == true && wcReq.afterScreenshot == "/tmp/changed.png",
                  "wait-change wrong: \(wcReq)")

        guard case .request(let wsReq, _, _, _) = AutomationCLIParser.parse([
            "wait-stable", "--stable-ms", "600", "--threshold", "0.01"
        ]) else { throw Failure(description: "wait-stable parse failed") }
        try check(wsReq.command == "wait-stable" && wsReq.stableMs == 600 && wsReq.threshold == 0.01, "wait-stable wrong")

        let batchJSON = #"[{"command":"move","x":100,"y":200},{"command":"sleep","ms":100},{"command":"press-key","key":"shift"}]"#
        guard case .request(let batchReq, _, _, _) = AutomationCLIParser.parse([
            "run", "--json", batchJSON, "--stop-on-error", "on"
        ]) else { throw Failure(description: "batch/run parse failed") }
        try check(batchReq.command == "batch" && batchReq.batchSteps?.count == 3 && batchReq.stopOnError == true,
                  "batch req wrong: \(batchReq)")

        guard case .request(let usbTextReq, _, _, _) = AutomationCLIParser.parse([
            "usb-send-text", "--text", "你好世界", "--filename", "note.txt", "--crlf-bom", "--no-eject", "--volume", "NANOKVM"
        ]) else { throw Failure(description: "usb-send-text parse failed") }
        try check(usbTextReq.command == "usb-send-text" && usbTextReq.usbFilename == "note.txt" &&
                  usbTextReq.usbLegacyCRLF == true && usbTextReq.usbEject == false && usbTextReq.usbVolume == "NANOKVM",
                  "usb-send-text wrong")

        guard case .request(let usbFilesReq, _, _, _) = AutomationCLIParser.parse([
            "usb-send-files", "/tmp/a.txt", "/tmp/b.txt"
        ]) else { throw Failure(description: "usb-send-files parse failed") }
        try check(usbFilesReq.usbFiles == ["/tmp/a.txt", "/tmp/b.txt"], "usb-send-files wrong")

        guard case .installCLI(let dir) = AutomationCLIParser.parse(["install-cli", "--dir", "/usr/local/bin"]) else {
            throw Failure(description: "install-cli parse failed")
        }
        try check(dir == "/usr/local/bin", "install-cli dir wrong")

        // Compact payload omits status bloat while keeping core action results.
        var fullRes = AutomationResponse(ok: true)
        fullRes.version = "1.5.0"
        fullRes.routingState = "键鼠正在转发"
        fullRes.elapsedMs = 42
        fullRes.hidX = 2048
        fullRes.hidY = 2048
        let compactData = try JSONEncoder().encode(fullRes.compactPayload())
        let compactStr = String(data: compactData, encoding: .utf8) ?? ""
        try check(compactStr.contains("\"ok\":true") && compactStr.contains("\"hidX\":2048") && !compactStr.contains("routingState"),
                  "compact payload wrong: \(compactStr)")

        // Reject invalid CLI combinations.
        let badInvocations: [[String]] = [
            ["move", "--x", "10"],
            ["click", "--x", "10", "--y", "20", "--modifiers", "win"],
            ["click", "--x", "10", "--y", "20", "--count", "4"],
            ["click", "--x", "10", "--y", "20", "--boxes"],
            ["click", "--x", "10", "--y", "20", "--after-region", "0,0,0.5,0.5"],
            ["click", "--x", "10", "--y", "20", "--region", "0,0,0.5,0.5"],
            ["click", "--x", "10", "--y", "20", "--after-delay-ms", "10001"],
            ["drag", "--from-x", "0", "--from-y", "0", "--to-x", "10", "--to-y", "10", "--button", "middle"],
            ["scroll", "--x", "100", "--delta", "-3"],
            ["scroll", "--delta", "0"],
            ["status", "--after-delay-ms", "100"],
            ["type-secret", "--stdin", "--after-ocr"],
            ["type-secret", "--stdin", "--unicode"],
            ["screenshot", "--out", "/tmp/a.png", "--boxes"],
            ["screenshot", "--out", "/tmp/a.png", "--format", "bmp"],
            ["screenshot", "--out", "/tmp/a.png", "--quality", "2.0"],
            ["screenshot", "--out", "/tmp/a.png", "--max-dim", "8"],
            ["ocr", "--level", "turbo"],
            ["batch", "--json", #"[{"command":"batch"}]"#],
            ["batch", "--json", "[]"]
        ]
        for args in badInvocations {
            let parsed = AutomationCLIParser.parse(args, readStdin: { "secret" })
            guard case .failure = parsed else {
                throw Failure(description: "expected CLI parse failure for \(args), got \(parsed)")
            }
        }
    }

    private static func imageToolsBlackFrameResizeDiffAndPadding() throws {
        func makeSolid(w: Int, h: Int, r: CGFloat, g: CGFloat, b: CGFloat) throws -> CGImage {
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw Failure(description: "failed to allocate \(w)x\(h)")
            }
            ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            guard let cg = ctx.makeImage() else { throw Failure(description: "makeImage failed") }
            return cg
        }
        let black = try makeSolid(w: 1920, h: 1080, r: 0, g: 0, b: 0)
        let darkGray = try makeSolid(w: 1920, h: 1080, r: 0.15, g: 0.15, b: 0.15)
        let bright = try makeSolid(w: 1920, h: 1080, r: 0.9, g: 0.9, b: 0.9)

        // P0-3: Black-frame detector.
        try check(ScreenTools.isBlackFrame(black), "pure black frame not detected")
        try check(!ScreenTools.isBlackFrame(darkGray), "dark gray UI falsely marked black")
        try check(ScreenTools.isBlackSample([0, 2, 5, 255, 8, 8, 8, 255]), "near-black sample rejected")
        try check(!ScreenTools.isBlackSample([0, 0, 20, 255]), "non-black sample accepted")

        // P1-2: Proportional resize + JPEG encoding.
        let downscaled = ScreenTools.resized(bright, maxDimension: 960)
        try check(downscaled.width == 960 && downscaled.height == 540,
                  "resized 1080p->960 wrong: \(downscaled.width)x\(downscaled.height)")
        let unchanged = ScreenTools.resized(downscaled, maxDimension: 1920)
        try check(unchanged.width == 960 && unchanged.height == 540, "resized should not upscale")
        let jpeg = ScreenTools.encodeImage(downscaled, format: .jpeg, quality: 0.8)
        try check(jpeg != nil && jpeg!.starts(with: [0xFF, 0xD8]), "JPEG encoding failed")

        // P1-3: Visual fingerprint & frame diffing.
        guard let fpBlack = ScreenTools.frameFingerprint(black),
              let fpBlack2 = ScreenTools.frameFingerprint(black),
              let fpBright = ScreenTools.frameFingerprint(bright) else {
            throw Failure(description: "frameFingerprint failed")
        }
        let same = ScreenTools.framesDiffer(fpBlack, fpBlack2)
        try check(!same.differ && same.diffScore == 0, "identical frames reported different: \(same)")
        let diff = ScreenTools.framesDiffer(fpBlack, fpBright)
        try check(diff.differ && diff.diffScore == 1.0, "black vs bright diff wrong: \(diff)")

        // P2-1: OCR upscaling + padding.
        let smallCrop = try makeSolid(w: 192, h: 86, r: 1, g: 1, b: 1)
        let tight = ScreenTools.preparedForOCR(smallCrop)
        try check(tight.width == 576 && tight.height == 258, "tight crop not 3x upscaled: \(tight.width)x\(tight.height)")
        let padded = ScreenTools.preparedForOCRWithPadding(smallCrop, padding: 16)
        try check(padded.image.width == 608 && padded.image.height == 290,
                  "padded tight crop size wrong: \(padded.image.width)x\(padded.image.height)")
        let fullPadded = ScreenTools.preparedForOCRWithPadding(bright, padding: 16)
        try check(fullPadded.image.width == 1920 && fullPadded.image.height == 1080 &&
                  fullPadded.contentRectNormalized == CGRect(x: 0, y: 0, width: 1, height: 1),
                  "full frame should not be padded")

        // Region crop dimensions.
        guard let cropped = ScreenTools.crop(bright, normalizedRect: CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.25)) else {
            throw Failure(description: "region crop failed")
        }
        try check(cropped.width == 960 && cropped.height == 270, "cropped size wrong: \(cropped.width)x\(cropped.height)")

        let assembled = ScreenTools.assembleOCRLines([
            ("Nano Test 42", CGRect(x: 0.01, y: 0.75, width: 0.4, height: 0.12)),
            ("B", CGRect(x: 0.25, y: 0.50, width: 0.04, height: 0.12)),
            ("A", CGRect(x: 0.01, y: 0.50, width: 0.04, height: 0.12)),
            ("OK中文测试", CGRect(x: 0.01, y: 0.25, width: 0.35, height: 0.12)),
        ])
        try check(assembled == "Nano Test 42\nA B\nOK中文测试", "assembled mixed OCR wrong: \(assembled)")
    }

    private static func backgroundStartMenuSuppression() throws {
        // 1. Background solo Command tap must NOT emit Win key (prevents Start Menu popups).
        var input = InputState()
        let down = input.flagsChanged(.leftCommand, allowSoloCommandTap: false)
        let up = input.flagsChanged([], allowSoloCommandTap: false)
        try check(down.isEmpty && up.isEmpty && input.suppressedSoloCommandTapCount == 1,
                  "background solo Command leaked Win: down=\(down) up=\(up)")

        // 2. Background Command+R chord MUST still work normally.
        let d2 = input.flagsChanged(.leftCommand, allowSoloCommandTap: false)
        let rDown = input.keyDown(keyCode: 15, modifiers: .leftCommand)
        let rUp = input.keyUp(keyCode: 15)
        let u2 = input.flagsChanged([], allowSoloCommandTap: false)
        try check(d2.isEmpty && rDown.last == KeyboardReport(modifiers: HIDModifiers.leftCommand.rawValue, keys: [21]) &&
                  rUp == [KeyboardReport(modifiers: HIDModifiers.leftCommand.rawValue)] && u2 == [KeyboardReport()],
                  "background Win+R broken")

        // 3. Foreground solo Command tap still works when allowSoloCommandTap == true.
        let fgDown = input.flagsChanged(.leftCommand, allowSoloCommandTap: true)
        let fgUp = input.flagsChanged([], allowSoloCommandTap: true)
        try check(fgDown.isEmpty && fgUp == [KeyboardReport(modifiers: HIDModifiers.leftCommand.rawValue), KeyboardReport()],
                  "foreground solo Win tap regressed")
    }

    private static func localSocketRoundTrip() throws {
        let dir = URL(fileURLWithPath: "/tmp/nk-sock-\(getpid())-\(UInt32.random(in: 1000...9999))", isDirectory: true)
        let sockURL = dir.appendingPathComponent("c.sock")
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = AutomationServer(socketURL: sockURL) { req, reply in
            if req.command == "status" {
                var res = AutomationResponse(ok: true)
                res.routingState = "键鼠正在转发"
                res.version = "1.5.0"
                res.build = "11"
                res.macScreenLocked = false
                res.measuredFPS = 60.0
                reply(res)
            } else if req.command == "ocr" {
                var res = AutomationResponse(ok: true)
                res.text = "确定"
                res.lines = ["确定"]
                res.empty = false
                if req.includeBoxes == true {
                    res.items = [AutomationOCRItem(
                        text: "确定", x: 0.25, y: 0.5, width: 0.1, height: 0.05,
                        px: 480, py: 540, pwidth: 192, pheight: 54, cx: 576, cy: 567
                    )]
                }
                reply(res)
            } else {
                reply(AutomationResponse(ok: false, error: "bad cmd"))
            }
        }
        try check(server.start(), "failed to start AutomationServer")
        defer { server.stop() }

        // Check strict 0600 permissions on socket and 0700 on directory.
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        let dirPerm = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        try check((dirPerm & 0o777) == 0o700, "dir perms not 0700: \(String(dirPerm, radix: 8))")
        let sockAttrs = try FileManager.default.attributesOfItem(atPath: sockURL.path)
        let sockPerm = (sockAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        try check((sockPerm & 0o777) == 0o600, "socket perms not 0600: \(String(sockPerm, radix: 8))")

        func roundTrip(_ req: AutomationRequest) throws -> AutomationResponse? {
            var gotResponse: AutomationResponse?
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
                defer { if fd >= 0 { Darwin.close(fd) } }
                guard fd >= 0 else { done.signal(); return }
                var noSigPipe: Int32 = 1
                _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                var addr = sockaddr_un()
                addr.sun_family = sa_family_t(AF_UNIX)
                withUnsafeMutableBytes(of: &addr.sun_path) { buf in
                    let bytes = Array(sockURL.path.utf8)
                    buf.copyBytes(from: bytes)
                    buf[bytes.count] = 0
                }
                let rc = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                guard rc == 0 else { done.signal(); return }
                var body = try! JSONEncoder().encode(req)
                body.append(10)
                body.withUnsafeBytes { _ = Darwin.write(fd, $0.baseAddress!, body.count) }
                _ = Darwin.shutdown(fd, SHUT_WR)
                var out = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
                    if n > 0 { out.append(contentsOf: buf.prefix(n)) }
                    else { break }
                }
                if let nl = out.firstIndex(of: 10) { out = out.prefix(nl) }
                gotResponse = try? JSONDecoder().decode(AutomationResponse.self, from: out)
                done.signal()
            }
            let deadline = Date().addingTimeInterval(3)
            while done.wait(timeout: .now()) != .success && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return gotResponse
        }

        let statusRes = try roundTrip(AutomationRequest(command: "status"))
        try check(statusRes?.ok == true && statusRes?.build == "11" && statusRes?.macScreenLocked == false && statusRes?.measuredFPS == 60.0,
                  "unexpected status response: \(String(describing: statusRes))")

        let ocrPlain = try roundTrip(AutomationRequest(command: "ocr"))
        try check(ocrPlain?.ok == true && ocrPlain?.text == "确定" && ocrPlain?.empty == false && ocrPlain?.items == nil,
                  "plain ocr leaked items: \(String(describing: ocrPlain))")

        var ocrBoxesReq = AutomationRequest(command: "ocr")
        ocrBoxesReq.includeBoxes = true
        let ocrBoxes = try roundTrip(ocrBoxesReq)
        try check(ocrBoxes?.ok == true && ocrBoxes?.items?.count == 1 && ocrBoxes?.items?[0].cx == 576,
                  "ocr --boxes round-trip failed: \(String(describing: ocrBoxes))")
    }

    static func runAll() throws {
        try protocolAndKeyMapping()
        try coordinateMappingAndValidation()
        try mouseHIDFrameSequences()
        try visionBoundingBoxConversion()
        try altGBKAndFastTextTyper()
        try cliArgumentParsingAndPostObservation()
        try imageToolsBlackFrameResizeDiffAndPadding()
        try backgroundStartMenuSuppression()
        try localSocketRoundTrip()
    }
}
