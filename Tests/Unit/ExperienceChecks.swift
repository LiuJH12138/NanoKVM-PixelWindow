import CoreGraphics
import Foundation

enum ExperienceChecks {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String,
                               line: Int = #line) throws {
        if !condition() { throw Failure(description: "ExperienceChecks.swift:\(line) \(message())") }
    }

    static func runAll() throws {
        try keyboardMappingModes()
        try extendedRoutingAndCombos()
        try multilineTextTyper()
        try snapZoomAndLayout()
        try magnificationAndRegionCrop()
        try frameRateAndOCRAssembly()
        try screenshotCropAndSave()
    }

    private static func keyboardMappingModes() throws {
        let neutral = KeyboardReport()

        // Mac-friendly mode: Cmd+C -> Ctrl+C without leaking Win on down or up.
        var input = InputState()
        input.mappingMode = .macFriendly
        try expect(input.flagsChanged(.leftCommand).isEmpty, "macFriendly bare Cmd leaked")
        let copyDown = input.keyDown(keyCode: 8, modifiers: .leftCommand) // C -> usage 6
        try expect(copyDown == [KeyboardReport(modifiers: HIDModifiers.leftControl.rawValue),
                                KeyboardReport(modifiers: HIDModifiers.leftControl.rawValue, keys: [6])],
                   "macFriendly Cmd+C reports \(copyDown)")
        let copyUp = input.keyUp(keyCode: 8)
        try expect(copyUp == [KeyboardReport(modifiers: HIDModifiers.leftControl.rawValue)],
                   "macFriendly Cmd+C keyUp leaked Win \(copyUp)")
        // Follow immediately with Cmd+Z while still holding Command.
        let undoDown = input.keyDown(keyCode: 6, modifiers: .leftCommand) // Z -> usage 29
        try expect(undoDown == [KeyboardReport(modifiers: HIDModifiers.leftControl.rawValue, keys: [29])],
                   "chained Cmd+Z lost Ctrl latch \(undoDown)")
        try expect(input.flagsChanged([]) == [neutral] && input.keys.isEmpty, "macFriendly release failed")

        // Cmd+W forwards Ctrl+W in macFriendly & swap modes instead of closing app.
        try expect(InputState.keyEquivalentDecision(keyCode: 13, modifiers: .leftCommand, mode: .standard) == .passToAppKit,
                   "standard Cmd+W changed")
        try expect(InputState.keyEquivalentDecision(keyCode: 13, modifiers: .leftCommand, mode: .macFriendly) == .forwardToRemote,
                   "macFriendly Cmd+W did not forward")
        try expect(InputState.keyEquivalentDecision(keyCode: 12, modifiers: .leftCommand, mode: .macFriendly) == .passToAppKit,
                   "macFriendly Cmd+Q must remain local")
        try expect(InputState.keyEquivalentDecision(keyCode: 9, modifiers: .leftCommand, mode: .macFriendly,
                                                    cmdVPastesRemote: false) == .macPaste,
                   "default Cmd+V did not route to macPaste")
        try expect(InputState.keyEquivalentDecision(keyCode: 9, modifiers: .leftCommand, mode: .macFriendly,
                                                    cmdVPastesRemote: true) == .forwardToRemote,
                   "cmdVPastesRemote did not forward Cmd+V")

        // Cmd+D (keyCode 2, usage 7) stays Win+D in macFriendly mode so Windows desktop shortcuts work.
        input.reset()
        input.mappingMode = .macFriendly
        _ = input.flagsChanged(.leftCommand)
        let winD = input.keyDown(keyCode: 2, modifiers: .leftCommand)
        try expect(winD == [KeyboardReport(modifiers: HIDModifiers.leftCommand.rawValue),
                            KeyboardReport(modifiers: HIDModifiers.leftCommand.rawValue, keys: [7])],
                   "macFriendly Cmd+D should stay Win+D \(winD)")
        try expect(input.flagsChanged([]) == [neutral], "Cmd+D release")

        // Swap Command <-> Control mode preserves handedness.
        input.reset()
        input.mappingMode = .swapCommandControl
        try expect(HIDModifiers.rightCommand.swappingCommandAndControl == .rightControl, "right Cmd -> Ctrl")
        try expect(HIDModifiers.rightControl.swappingCommandAndControl == .rightCommand, "right Ctrl -> Cmd")
        _ = input.flagsChanged(.rightCommand)
        let swappedA = input.keyDown(keyCode: 0, modifiers: .rightCommand)
        try expect(swappedA == [KeyboardReport(modifiers: HIDModifiers.rightControl.rawValue),
                                KeyboardReport(modifiers: HIDModifiers.rightControl.rawValue, keys: [4])],
                   "swap right Cmd+A \(swappedA)")
        try expect(input.flagsChanged([]) == [neutral], "swap release")
    }

    private static func extendedRoutingAndCombos() throws {
        for state: InputRoutingState in [.viewOnly, .frozen, .selectingRegion] {
            try expect(!state.allowsForwarding && state.pauseReason != nil && !state.statusSummary.isEmpty,
                       "non-forwarding state \(state)")
        }
        try expect(SpecialKeyCombo.allCases.count == 12, "expected 12 special combos")
        for combo in SpecialKeyCombo.allCases {
            try expect(!combo.title.isEmpty && combo.reports.last == KeyboardReport(),
                       "combo \(combo) must end with neutral report")
        }
    }

    private static func multilineTextTyper() throws {
        // Default single-line validation still rejects tab and newline.
        try expect(TextTyper.validate("a\tb") != nil && TextTyper.validate("a\nb") != nil,
                   "default validate accepted tab/newline")
        // Multiline validation accepts tab and CRLF/LF/CR.
        try expect(TextTyper.validate("a\tb\r\nc\rd\ne", allowMultiline: true) == nil,
                   "multiline validate rejected valid ASCII")
        try expect(TextTyper.validate("hello\u{0007}", allowMultiline: true) != nil,
                   "multiline validate accepted bell control char")
        try expect(TextTyper.validate("中文\n", allowMultiline: true) != nil,
                   "multiline validate accepted non-ASCII")

        // CRLF collapses to a single Enter (usage 40) and Tab maps to usage 43.
        var typer = try TextTyper("a\r\n\tb", allowMultiline: true)
        try expect(typer.progress.totalCount == 4, "CRLF should count as 1 Enter, got \(typer.progress.totalCount)")
        var pressedUsages: [UInt8] = []
        var seq: UInt64 = 1
        while let report = typer.nextReport(sequence: seq) {
            if let key = report.keys.first { pressedUsages.append(key) }
            typer.acknowledge(sequence: seq)
            seq += 1
        }
        try expect(typer.isFinished && pressedUsages == [4, 40, 43, 5],
                   "multiline usages \(pressedUsages)")

        // TextSummary classification.
        let s1 = TextTyper.summarize("abc 123")
        try expect(s1.isSingleLineASCII && s1.isMultilineASCII && !s1.containsNonASCII && s1.lineCount == 1, "single ASCII")
        let s2 = TextTyper.summarize("line1\r\nline2\tcol")
        try expect(!s2.isSingleLineASCII && s2.isMultilineASCII && !s2.containsNonASCII && s2.lineCount == 2, "multi ASCII")
        let s3 = TextTyper.summarize("你好\n世界")
        try expect(!s3.isMultilineASCII && s3.containsNonASCII && s3.lineCount == 2, "chinese text")
    }

    private static func snapZoomAndLayout() throws {
        try expect(snapZoomToNative(0.975) == 1 && snapZoomToNative(1.025) == 1, "near 1.0 should snap")
        try expect(snapZoomToNative(0.95) == 0.95 && snapZoomToNative(1.05) == 1.05, "outside tolerance snapped")
        try expect(snapZoomToNative(.nan).isNaN, "NaN safety")

        let area = CGRect(x: -1920, y: 25, width: 1920, height: 1055)
        let pixels = CGSize(width: 1920, height: 1080)
        for scale: CGFloat in [1, 2] {
            for pos in WindowSnapPosition.allCases {
                let frame = snappedFrame(pixels: pixels, currentWidth: 960, position: pos, area: area, scale: scale)
                try expect(area.contains(frame) && frame.width >= minimumWindowWidth,
                           "snapped \(pos) @\(scale) out of area \(frame)")
                for value in [frame.minX, frame.minY, frame.width, frame.height] {
                    try expect((value * scale).rounded() == value * scale, "snapped off pixel grid \(frame) @\(scale)")
                }
            }
        }
        let left = snappedFrame(pixels: pixels, currentWidth: 960, position: .leftHalf, area: area, scale: 2)
        let right = snappedFrame(pixels: pixels, currentWidth: 960, position: .rightHalf, area: area, scale: 2)
        try expect(left.minX == area.minX && right.maxX == area.maxX && left.width == right.width,
                   "half-screen snap mismatch")
    }

    private static func magnificationAndRegionCrop() throws {
        var mag = MagnificationState()
        let bounds = CGRect(x: 0, y: 0, width: 960, height: 540)
        let anchor = CGPoint(x: 0.5, y: 0.5)
        try expect(!mag.isActive && mag.scale == 1, "initial magnification")
        mag.step(delta: 1, at: anchor)
        try expect(mag.isActive && mag.scale == 1.5, "step to 1.5x")
        mag.step(delta: 1, at: anchor)
        try expect(mag.scale == 2, "step to 2x")
        mag.step(delta: 1, at: anchor)
        try expect(mag.scale == 3, "step to 3x")
        mag.step(delta: 1, at: anchor)
        try expect(mag.scale == 4, "step to 4x")
        mag.panBy(CGPoint(x: 9999, y: -9999), in: bounds)
        let view = mag.viewport(in: bounds)
        try expect(view.contains(bounds) && view.minX == bounds.minX && view.maxY == bounds.maxY,
                   "magnified pan exposed exterior \(view)")
        mag.step(delta: -1, at: anchor)
        try expect(mag.scale == 3, "step down to 3x")
        mag.reset()
        try expect(!mag.isActive && mag.viewport(in: bounds) == bounds, "reset magnification")

        // Region selection crop in normal 1x view (AppKit bottom-left -> top-left normalized video rect).
        let topLeftQuarter = CGRect(x: 0, y: 270, width: 480, height: 270)
        let norm1x = normalizedVideoRect(topLeftQuarter, in: bounds, aspect: 16 / 9)
        try expect(norm1x == CGRect(x: 0, y: 0, width: 0.5, height: 0.5),
                   "1x region crop \(String(describing: norm1x))")

        // Region selection crop while magnified 2x centered at (0.5, 0.5): entire view shows central 50%x50% of video.
        mag.setScale(2, at: CGPoint(x: 0.5, y: 0.5))
        let norm2x = normalizedVideoRect(bounds, in: mag.viewport(in: bounds), aspect: 16 / 9)
        try expect(norm2x == CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
                   "2x magnified region crop \(String(describing: norm2x))")

        // Black-bar-only selection in a letterboxed viewport must return nil (never silently become full-screen OCR).
        let tallBounds = CGRect(x: 0, y: 0, width: 960, height: 800)
        let bottomLetterbox = CGRect(x: 100, y: 10, width: 200, height: 80)
        try expect(normalizedVideoRect(bottomLetterbox, in: tallBounds, aspect: 16 / 9) == nil,
                   "letterbox-only drag produced non-nil crop")

        // Cursor-locked zoom: zoom at left, pan, then zoom at a new point on the right -> video pixel under cursor stays fixed.
        mag.reset()
        mag.step(delta: 1, around: CGPoint(x: 200, y: 150), in: bounds)
        mag.panBy(CGPoint(x: 40, y: -30), in: bounds)
        let targetCursor = CGPoint(x: 680, y: 360)
        let beforePos = videoPosition(targetCursor, in: mag.viewport(in: bounds), aspect: 16 / 9)
        mag.step(delta: 1, around: targetCursor, in: bounds)
        let afterPos = videoPosition(targetCursor, in: mag.viewport(in: bounds), aspect: 16 / 9)
        try expect(beforePos != nil && afterPos != nil &&
                   abs(beforePos!.x - afterPos!.x) < 1e-9 && abs(beforePos!.y - afterPos!.y) < 1e-9,
                   "cursor-locked zoom drifted \(String(describing: beforePos)) -> \(String(describing: afterPos))")

        // Multiline TextSummary enter/tab/normalized counts.
        let summary = TextTyper.summarize("a\r\nb\nc\td")
        try expect(summary.enterCount == 2 && summary.tabCount == 1 && summary.normalizedByteCount == 7,
                   "multiline summary counts \(summary)")

        // CaptureMetrics prefers negotiated device rate over 5 fps health sample rate.
        let metrics = CaptureMetrics(width: 1920, height: 1080, fps: 5, negotiatedFPS: 60, fourCC: "yuvs")
        try expect(metrics.displayRateText == "60 Hz" && metrics.summary == "1920×1080 · 60 Hz · YUVS",
                   "metrics summary \(metrics.summary)")
        let fallbackMetrics = CaptureMetrics(width: 1920, height: 1080, fps: 30, negotiatedFPS: 0, fourCC: "dmb1")
        try expect(fallbackMetrics.displayRateText == "30 fps", "fallback metrics \(fallbackMetrics.displayRateText)")
    }

    private static func frameRateAndOCRAssembly() throws {
        var tracker = FrameRateTracker()
        let step: UInt64 = 16_666_667 // ~60 fps
        for i: UInt64 in 0...60 {
            tracker.record(at: 1_000_000_000 + i * step)
        }
        try expect(abs(tracker.currentFPS - 60) < 1.0, "expected ~60 fps, got \(tracker.currentFPS)")
        tracker.record(at: 500) // Monotonic rollback resets cleanly.
        try expect(tracker.currentFPS == 0, "rollback did not reset FPS")

        // OCR line ordering: Vision uses bottom-left Y (larger Y = higher on screen).
        let observations: [(String, CGRect)] = [
            ("BottomLine", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.05)),
            ("RightWord", CGRect(x: 0.5, y: 0.805, width: 0.2, height: 0.05)),
            ("LeftWord", CGRect(x: 0.1, y: 0.80, width: 0.2, height: 0.05)),
            ("   ", CGRect(x: 0.1, y: 0.5, width: 0.1, height: 0.05))
        ]
        let assembled = ScreenTools.assembleOCRLines(observations)
        try expect(assembled == "LeftWord RightWord\nBottomLine", "OCR reading order mismatch: \(assembled)")
    }

    private static func screenshotCropAndSave() throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: 100, height: 60, bitsPerComponent: 8, bytesPerRow: 400,
                                  space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let image = ctx.makeImage() else {
            throw Failure(description: "failed to synthesize CGImage")
        }
        guard let cropped = ScreenTools.crop(image, normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.5)) else {
            throw Failure(description: "crop returned nil")
        }
        try expect(cropped.width == 50 && cropped.height == 30, "cropped size \(cropped.width)x\(cropped.height)")

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("NanoKVM-ScreenshotChecks-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let first = try ScreenTools.savePNG(cropped, to: tmp, date: fixedDate)
        let second = try ScreenTools.savePNG(cropped, to: tmp, date: fixedDate)
        try expect(first.path != second.path && second.lastPathComponent.hasSuffix("-2.png"),
                   "duplicate timestamp overwrote screenshot: \(first.lastPathComponent) vs \(second.lastPathComponent)")
        let data = try Data(contentsOf: first)
        try expect(data.starts(with: [0x89, 0x50, 0x4E, 0x47]), "saved file is not valid PNG")

        // Verify background async PNG export completes off the main thread and writes a valid PNG.
        var asyncURL: URL?
        var asyncError: Error?
        ScreenTools.savePNGAsync(cropped, to: tmp, date: fixedDate) { result in
            switch result {
            case .success(let url): asyncURL = url
            case .failure(let err): asyncError = err
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 2.0
        while asyncURL == nil && asyncError == nil && ProcessInfo.processInfo.systemUptime < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005))
        }
        try expect(asyncError == nil && asyncURL != nil && asyncURL!.lastPathComponent.hasSuffix("-3.png"),
                   "async PNG save failed: \(String(describing: asyncURL)) \(String(describing: asyncError))")
    }
}
