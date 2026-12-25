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

        // All 12 special combos reachable via string names.
        let names = ["ctrl-alt-del", "win-l", "alt-tab", "print-screen", "ctrl-shift-esc",
                     "win-tab", "win-d", "win-e", "win-v", "win-shift-s", "alt-f4", "ctrl-alt-tab"]
        for name in names {
            try check(AutomationProtocol.specialCombo(named: name) != nil, "missing combo \(name)")
        }
        try check(AutomationProtocol.specialCombo(named: "nope") == nil, "invalid combo accepted")

        // Region bounds validation.
        try check(AutomationRegion(x: 0.1, y: 0.2, width: 0.5, height: 0.3).cgRect != nil, "valid region rejected")
        try check(AutomationRegion(x: -0.1, y: 0, width: 0.5, height: 0.5).cgRect == nil, "negative region accepted")
        try check(AutomationRegion(x: 0.8, y: 0, width: 0.5, height: 0.5).cgRect == nil, "overflow region accepted")
        try check(AutomationRegion(x: 0, y: 0, width: 0, height: 0.5).cgRect == nil, "empty region accepted")
    }

    private static func coordinateMappingAndValidation() throws {
        // Raw pixel coordinates (1920x1080) -> CH9329 0..4095.
        let origin = try AutomationProtocol.resolveMouseCoordinate(x: 0, y: 0, normalized: false, videoWidth: 1920, videoHeight: 1080).get()
        try check(origin.hidX == 0 && origin.hidY == 0, "origin pixel wrong: \(origin)")

        let center = try AutomationProtocol.resolveMouseCoordinate(x: 960, y: 540, normalized: false, videoWidth: 1920, videoHeight: 1080).get()
        try check(center.hidX == 2048 && center.hidY == 2048, "center pixel wrong: \(center)")

        let maxPixel = try AutomationProtocol.resolveMouseCoordinate(x: 1919, y: 1079, normalized: false, videoWidth: 1920, videoHeight: 1080).get()
        try check(maxPixel.hidX == 4093 && maxPixel.hidY == 4091, "max pixel wrong: \(maxPixel)")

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

    private static func cliArgumentParsingAndPostObservation() throws {
        // Mouse commands & aliases.
        guard case .request(let moveReq, _, _) = AutomationCLIParser.parse(["move", "--x", "120", "--y", "340"]) else {
            throw Failure(description: "move parse failed")
        }
        try check(moveReq.command == "move" && moveReq.x == 120 && moveReq.y == 340 && moveReq.normalized == nil,
                  "move req wrong: \(moveReq)")

        guard case .request(let dblReq, _, _) = AutomationCLIParser.parse([
            "double-click", "--x", "0.5", "--y", "0.25", "--norm", "--modifiers", "ctrl,shift",
            "--after-ocr", "--boxes", "--after-region", "0.1,0.1,0.8,0.8"
        ]) else { throw Failure(description: "double-click parse failed") }
        try check(dblReq.command == "double-click" && dblReq.count == 2 && dblReq.normalized == true &&
                  dblReq.modifiers == ["ctrl", "shift"] && dblReq.afterOCR == true && dblReq.includeBoxes == true &&
                  dblReq.afterRegion == AutomationRegion(x: 0.1, y: 0.1, width: 0.8, height: 0.8),
                  "double-click req wrong: \(dblReq)")
        let dblObs = try AutomationProtocol.resolvePostObservation(for: dblReq).get()
        try check(dblObs.delayMs == 150 && dblObs.runOCR && dblObs.includeBoxes && dblObs.needsFrame,
                  "default after-delay-ms should be 150: \(dblObs)")

        guard case .request(let rclickReq, _, _) = AutomationCLIParser.parse([
            "right-click", "--x", "500", "--y", "300", "--after-delay-ms", "0", "--after-screenshot", "/tmp/after.png"
        ]) else { throw Failure(description: "right-click parse failed") }
        try check(rclickReq.button == "right" && rclickReq.afterDelayMs == 0 && rclickReq.afterScreenshot == "/tmp/after.png",
                  "right-click req wrong: \(rclickReq)")
        let rclickObs = try AutomationProtocol.resolvePostObservation(for: rclickReq).get()
        try check(rclickObs.delayMs == 0 && rclickObs.screenshotPath == "/tmp/after.png" && rclickObs.hasAny,
                  "explicit 0ms delay must override default: \(rclickObs)")

        guard case .request(let dragReq, _, let dragTimeout) = AutomationCLIParser.parse([
            "drag", "--from-x", "10", "--from-y", "20", "--to-x", "300", "--to-y", "400",
            "--button", "left", "--steps", "12", "--duration-ms", "2000",
            "--after-delay-ms", "500", "--after-screenshot", "/tmp/d.png", "--after-ocr"
        ]) else { throw Failure(description: "drag parse failed") }
        try check(dragReq.steps == 12 && dragReq.durationMs == 2000 && dragTimeout >= 55,
                  "drag req/timeout wrong: \(dragReq) timeout=\(dragTimeout)")

        // Negative delta must parse cleanly (not mistaken for an unknown flag).
        guard case .request(let scrollReq, _, _) = AutomationCLIParser.parse([
            "scroll", "--delta", "-5", "--repeat", "3"
        ]) else { throw Failure(description: "scroll negative delta parse failed") }
        try check(scrollReq.delta == -5 && scrollReq.repeatCount == 3 && scrollReq.x == nil && scrollReq.y == nil,
                  "scroll req wrong: \(scrollReq)")

        // OCR --boxes and screenshot --region.
        guard case .request(let ocrReq, _, _) = AutomationCLIParser.parse([
            "ocr", "--region", "0.0,0.1,0.5,0.5", "--boxes"
        ]) else { throw Failure(description: "ocr --boxes parse failed") }
        try check(ocrReq.includeBoxes == true && ocrReq.region != nil, "ocr req wrong")

        guard case .request(let shotReq, _, _) = AutomationCLIParser.parse([
            "screenshot", "--out", "/tmp/crop.png", "--region", "0.2,0.2,0.4,0.4"
        ]) else { throw Failure(description: "screenshot --region parse failed") }
        try check(shotReq.outputPath == "/tmp/crop.png" && shotReq.region != nil, "screenshot req wrong")

        // type-text with --after-ocr extends timeout cleanly.
        guard case .request(let typeReq, _, let typeTimeout) = AutomationCLIParser.parse([
            "type-text", "--text", "hello", "--after-ocr", "--after-delay-ms", "300"
        ]) else { throw Failure(description: "type-text --after-ocr parse failed") }
        try check(typeReq.afterOCR == true && typeReq.timeoutSeconds != nil && typeTimeout >= 45,
                  "type-text post-obs timeout wrong: \(typeTimeout)")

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
            ["screenshot", "--out", "/tmp/a.png", "--boxes"]
        ]
        for args in badInvocations {
            let parsed = AutomationCLIParser.parse(args, readStdin: { "secret" })
            guard case .failure = parsed else {
                throw Failure(description: "expected CLI parse failure for \(args), got \(parsed)")
            }
        }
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
                res.version = "1.4.2"
                res.build = "10"
                reply(res)
            } else if req.command == "ocr" {
                var res = AutomationResponse(ok: true)
                res.text = "确定"
                res.lines = ["确定"]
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
        try check(statusRes?.ok == true && statusRes?.build == "10" && statusRes?.routingState == "键鼠正在转发",
                  "unexpected status response: \(String(describing: statusRes))")

        let ocrPlain = try roundTrip(AutomationRequest(command: "ocr"))
        try check(ocrPlain?.ok == true && ocrPlain?.text == "确定" && ocrPlain?.lines == ["确定"] && ocrPlain?.items == nil,
                  "plain ocr leaked items: \(String(describing: ocrPlain))")

        var ocrBoxesReq = AutomationRequest(command: "ocr")
        ocrBoxesReq.includeBoxes = true
        let ocrBoxes = try roundTrip(ocrBoxesReq)
        try check(ocrBoxes?.ok == true && ocrBoxes?.items?.count == 1 && ocrBoxes?.items?[0].cx == 576,
                  "ocr --boxes round-trip failed: \(String(describing: ocrBoxes))")
    }

    private static func smallCropMixedOCRAndScreenshotRegion() throws {
        // Verify tight (192x86) and wide (1152x432) 1080p crops upscale for Vision single-glyph detection,
        // while full-frame 1920x1080 stays 1x, and same-row Tab tokens assemble left-to-right.
        func makeBlank(w: Int, h: Int) throws -> CGImage {
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let cg = ctx.makeImage() else {
                throw Failure(description: "failed to allocate \(w)x\(h) test image")
            }
            return cg
        }
        let full = try makeBlank(w: 1920, h: 1080)
        let tight = ScreenTools.preparedForOCR(try makeBlank(w: 192, h: 86))
        try check(tight.width == 576 && tight.height == 258, "tight crop not 3x upscaled: \(tight.width)x\(tight.height)")
        let wide = ScreenTools.preparedForOCR(try makeBlank(w: 1152, h: 432))
        try check(wide.width == 2304 && wide.height == 864, "wide crop not 2x upscaled: \(wide.width)x\(wide.height)")
        let fullPrepared = ScreenTools.preparedForOCR(full)
        try check(fullPrepared.width == 1920 && fullPrepared.height == 1080, "full frame unexpectedly resized: \(fullPrepared.width)x\(fullPrepared.height)")

        // Region screenshot crop writes exact cropped dimensions.
        guard let cropped = ScreenTools.crop(full, normalizedRect: CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.25)) else {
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

    static func runAll() throws {
        try protocolAndKeyMapping()
        try coordinateMappingAndValidation()
        try mouseHIDFrameSequences()
        try visionBoundingBoxConversion()
        try cliArgumentParsingAndPostObservation()
        try backgroundStartMenuSuppression()
        try localSocketRoundTrip()
        try smallCropMixedOCRAndScreenshotRegion()
    }
}
