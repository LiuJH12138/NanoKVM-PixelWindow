import AppKit

@MainActor
enum PanelChecks {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }

    private static func overlays() throws {
        let canvas = NSView(frame: NSRect(x: 0, y: 0, width: 960, height: 540))
        let host = NSWindow(contentRect: canvas.frame, styleMask: .borderless, backing: .buffered, defer: false)
        host.contentView = canvas
        defer { host.contentView = nil }
        let controller = Controller()
        let bar = QuickToolbarView(canvas: canvas)
        let badge = MagnifyBadgeView(canvas: canvas)
        let toast = ToastBanner(canvas: canvas)
        toast.badge = badge
        let hud = StatusHUD(canvas: canvas, controller: controller)
        func visibleButtons(in root: NSView) -> [NSButton] {
            root.subviews.filter { !$0.isHidden }.flatMap { view -> [NSButton] in
                if let button = view as? NSButton { return [button] }
                return visibleButtons(in: view)
            }
        }
        badge.update(scale: 3)
        let state = QuickToolbarView.State(dotColor: .green, metricsText: "2160p · 60fps", capsLock: true,
            numLock: true, magnified: true, magnificationScale: 3, viewOnly: true, frozen: true, audioOn: true,
            floating: true, fullScreen: false, mappingShortTitle: "", videoLive: true, inputReady: true)
        for width in [960, 640, 450, 320, 220, 160, 161, 960] {
            host.setFrame(NSRect(x: 0, y: 0, width: CGFloat(width), height: ceil(CGFloat(width) * 9 / 16)), display: false)
            hud.isHidden = true
            bar.setVisible(true, animated: false)
            bar.update(state)
            canvas.layoutSubtreeIfNeeded()
            try check(canvas.bounds.width == CGFloat(width), "AppKit constrained test window at \(width)")
            let buttons = bar.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
            try check(canvas.bounds.contains(bar.frame) && buttons.allSatisfy { bar.bounds.contains($0.frame) },
                      "toolbar overflow at \(width)")
            try check(buttons.last?.accessibilityIdentifier() == "kvm.bar.more" && buttons.count <= 11 &&
                      (width != 960 || buttons.count == 11) && (width != 160 || buttons.count < 5), "actions at \(width)")
            try check(zip(buttons, buttons.dropFirst()).allSatisfy { $0.frame.maxX <= $1.frame.minX }, "buttons overlap")
            var copied = false
            var viewed = false
            toast.showOCRResult("OCR 识别完成（剪贴板已更新，未覆盖）", view: { viewed = true }, copy: { copied = true })
            canvas.layoutSubtreeIfNeeded()
            try check(canvas.bounds.contains(toast.frame) && (badge.isHidden || !toast.frame.intersects(badge.frame)),
                      "overlapping bottom overlays")
            toast.show("普通状态提示")
            let labelHit = toast.hitTest(NSPoint(x: toast.frame.midX, y: toast.frame.maxY - 8))
            try check(labelHit === toast, "toast text click escaped")
            let actions = toast.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
            try check(actions.count == 2 && actions.allSatisfy { toast.bounds.contains($0.frame) } &&
                      !actions[0].frame.intersects(actions[1].frame), "OCR actions obscured")
            try check(!toast.frame.intersects(bar.frame), "toast overlaps toolbar at \(width)")
            bar.setVisible(false, animated: false)
            for typing in [false, true] {
                let progress = typing ? TextTypingProgress(confirmedCount: 1, totalCount: 99, uncertainInFlight: false) : nil
                hud.display(videoLine: "No video", inputLine: "A very long warning for the status panel",
                            retryCapture: true, retrySerial: false, showCameraSettings: true, typing: progress, hidden: false)
                canvas.layoutSubtreeIfNeeded()
                let hudButtons = visibleButtons(in: hud)
                try check(hudButtons.count == (typing ? 1 : 2) && bar.isHidden && canvas.bounds.contains(hud.frame),
                          "HUD actions unavailable at \(width)")
                for control in hudButtons {
                    let rect = control.convert(control.bounds, to: canvas)
                    try check(canvas.bounds.contains(rect) && !rect.intersects(toast.frame) &&
                              canvas.hitTest(NSPoint(x: rect.midX, y: rect.midY)) === control,
                              "HUD control obstructed at \(width)")
                }
            }
            let secret = TextTypingProgress(confirmedCount: 3, totalCount: 17, uncertainInFlight: false)
            hud.display(videoLine: "", inputLine: "正在键入密码…", retryCapture: false, retrySerial: false,
                        showCameraSettings: false, typing: secret, hidden: false, typingIsSecret: true)
            func showsProgress(_ view: NSView) -> Bool {
                !view.isHidden && (view is NSProgressIndicator || view.subviews.contains(where: showsProgress))
            }
            try check(!showsProgress(hud) && visibleButtons(in: hud).count == 1, "secret progress or missing cancel")
            actions.first { $0.title == "复制结果" }?.performClick(nil)
            try check(copied && !viewed && !badge.isHidden, "copy or restore badge failed")
            toast.showOCRResult("OCR", view: { viewed = true }, copy: {})
            toast.subviews.compactMap { $0 as? NSButton }.first { $0.title == "查看全文" }?.performClick(nil)
            try check(viewed, "view failed")
        }
    }

    static func runAll() throws {
        _ = NSApplication.shared
        try overlays()
        var results: [QuickSendTextPanel.Action] = []
        let panel = QuickSendTextPanel(initialText: "ordinary", canTypeDirect: true, canSendUSB: true) { results.append($0) }
        let views = panel.contentView!.subviews
        let secure = views.compactMap { $0 as? NSSecureTextField }.first!
        let plain = views.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first!
        let buttons = views.compactMap { $0 as? NSButton }
        let toggle = buttons.first { $0.title.contains("密码") }!
        let usb = buttons.first { $0.action == NSSelectorFromString("sendUSB") }!
        toggle.performClick(nil)
        try check(plain.string.isEmpty && !secure.isHidden && secure.stringValue.isEmpty, "plain preview survived password switch")
        secure.stringValue = "dummy"
        _ = panel.perform(usb.action!)
        try check(results.isEmpty, "USB bypass via selector")
        toggle.performClick(nil)
        try check(secure.stringValue.isEmpty && plain.string.isEmpty, "password survived plain switch")
        toggle.performClick(nil)
        panel.fill("dummy")
        _ = panel.perform(NSSelectorFromString("sendType"))
        guard case .typeASCII("dummy", false, true) = results.last else {
            throw Failure(description: "password toggle submitted as ordinary text")
        }
        panel.close()

        let editor = QuickSendTextPanel(initialText: "a", canTypeDirect: true, canSendUSB: true) { results.append($0) }
        let controls = editor.contentView!.subviews
        let text = controls.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first!
        let actions = controls.compactMap { $0 as? NSButton }
        let confirm = actions.first { $0.action == NSSelectorFromString("multilineToggled") }!
        let send = actions.first { $0.action == NSSelectorFromString("sendType") }!
        try check(send.keyEquivalent == "\r" && send.keyEquivalentModifierMask == .command, "bare Return submits")
        for extra in ["\n", "\t"] {
            editor.fill("a\nb")
            confirm.performClick(nil)
            text.insertText("x", replacementRange: NSRange(location: 0, length: 1))
            try check(confirm.state == .on && send.isEnabled, "ordinary edit reset confirmation")
            text.insertText(extra, replacementRange: NSRange(location: 1, length: 0))
            try check(confirm.state == .off && !send.isEnabled, "new Enter/Tab bypassed confirmation")
        }
        editor.close()

        let password = QuickSendTextPanel(mode: .password, initialText: "never show", canTypeDirect: true,
                                         canSendUSB: true) { results.append($0) }
        let fields = password.contentView!.subviews
        let field = fields.compactMap { $0 as? NSSecureTextField }.first!
        let preview = fields.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first!
        let pasteBtn = fields.compactMap { $0 as? NSButton }.first { $0.title == "填入剪贴板" }
        try check(pasteBtn?.isHidden == true, "password mode exposed paste-clipboard button")
        try check(password.initialFirstResponder === field && !field.isHidden && field.stringValue.isEmpty &&
                  preview.string.isEmpty, "password entry populated or exposed plain preview")
        let before = results.count
        for invalid in ["A\rB", "A\nB", "A\r\nB", "A\tB", "AéB", "A\u{7f}B"] {
            password.fill("valid")
            password.fill(invalid)
            try check(field.stringValue.isEmpty, "password silently normalized")
            field.stringValue = invalid
            _ = password.perform(NSSelectorFromString("sendType"))
            try check(results.count == before, "invalid password submitted")
        }
        password.fill(" Test! ")
        _ = password.perform(NSSelectorFromString("sendType"))
        guard case .typeASCII(" Test! ", false, true) = results.last else { throw Failure(description: "password altered") }
        try check(field.stringValue.isEmpty, "submitted password retained")
        for cancel in [false, true] {
            let p = QuickSendTextPanel(mode: .password, canTypeDirect: true, canSendUSB: true) { results.append($0) }
            let f = p.contentView!.subviews.compactMap { $0 as? NSSecureTextField }.first!
            p.fill("dummy")
            if cancel { p.cancelOperation(nil) } else { p.close() }
            try check(f.stringValue.isEmpty, "dismissed password retained")
        }
    }
}
