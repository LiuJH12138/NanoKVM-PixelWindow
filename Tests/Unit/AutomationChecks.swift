import AppKit
import Darwin
import Foundation

enum AutomationChecks {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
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
            var res = AutomationResponse(ok: req.command == "status", error: req.command == "status" ? nil : "bad cmd")
            res.routingState = "键鼠正在转发"
            res.version = "1.4.0"
            res.build = "8"
            reply(res)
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

        // Round-trip request from a client thread while pumping main RunLoop.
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
            var body = try! JSONEncoder().encode(AutomationRequest(command: "status"))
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
        try check(gotResponse?.ok == true && gotResponse?.build == "8" && gotResponse?.routingState == "键鼠正在转发",
                  "unexpected socket response: \(String(describing: gotResponse))")
    }

    private static func smallCropMixedOCR() throws {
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
        let tight = ScreenTools.preparedForOCR(try makeBlank(w: 192, h: 86))
        try check(tight.width == 576 && tight.height == 258, "tight crop not 3x upscaled: \(tight.width)x\(tight.height)")
        let wide = ScreenTools.preparedForOCR(try makeBlank(w: 1152, h: 432))
        try check(wide.width == 2304 && wide.height == 864, "wide crop not 2x upscaled: \(wide.width)x\(wide.height)")
        let full = ScreenTools.preparedForOCR(try makeBlank(w: 1920, h: 1080))
        try check(full.width == 1920 && full.height == 1080, "full frame unexpectedly resized: \(full.width)x\(full.height)")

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
        try backgroundStartMenuSuppression()
        try localSocketRoundTrip()
        try smallCropMixedOCR()
    }
}
