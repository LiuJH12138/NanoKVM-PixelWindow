import Foundation

/// No capture session, real clock, defaults or hardware are used by these checks.
enum CaptureGeometryChecks {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static func check(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String,
                              line: Int = #line) throws {
        if !condition() { throw Failure(description: "CaptureGeometryChecks:\(line) \(message())") }
    }

    static func runAll() throws {
        try fitting()
        try resizing()
        try mapping()
        try devices()
        try videoPairing()
        try formats()
        try health()
        try negotiatedDuration()
        try liveDelivery()
    }

    private static let screens = [
        CGRect(x: -1820.25, y: -515.75, width: 1610.5, height: 930.625),
        CGRect(x: -2774.75, y: -1400.25, width: 1700.875, height: 1134.75),
        CGRect(x: 0.125, y: 22.25, width: 1500.25, height: 875.125)
    ]
    private static let scales: [CGFloat] = [1, 2]
    private static let aspects: [CGFloat] = [16 / 9, 4 / 3, 16 / 10]

    private static func checkFrame(_ frame: CGRect, area: CGRect, scale: CGFloat) throws {
        try check(frame.size.width > 0 && frame.size.height > 0, "empty frame \(frame)")
        try check(area.contains(frame), "out of bounds \(frame) in \(area)")
        for value in [frame.minX, frame.minY, frame.width, frame.height] {
            try check((value * scale).rounded() == value * scale, "off pixel grid \(frame) @\(scale)")
        }
    }

    private static func fitting() throws {
        let source = CGSize(width: 1280, height: 720)
        let center = CGPoint(x: -900, y: 0)
        for scale in scales {
            let trap = fittedFrame(pixels: source, zoom: 0.35, area: screens[0], scale: scale, center: center)
            try check(trap.width * scale == 448 && trap.height * scale == 252, "0.35 zoom lost pixels: \(trap)")
            let narrow = CGRect(x: -220, y: -200, width: 120, height: 400)
            let small = fittedFrame(pixels: source, zoom: 0.01, area: narrow, scale: scale, center: center)
            try check(small.width == 120, "minimum width escaped narrow display")
            try checkFrame(small, area: narrow, scale: scale)
            let tiny = fittedFrame(pixels: .zero, zoom: 0, area: .zero, scale: scale, center: .zero)
            try check(tiny.width * scale == 1 && tiny.height * scale == 1, "degenerate display collapsed")
            for area in screens {
                let centers = [CGPoint(x: area.midX, y: area.midY), area.origin,
                               CGPoint(x: area.maxX + 500, y: area.maxY + 200),
                               CGPoint(x: area.minX - 100, y: area.midY + 0.875)]
                for pixels in [source, CGSize(width: 1920, height: 1200), CGSize(width: 1024, height: 768),
                               CGSize(width: 3840, height: 2160)] {
                    for zoom: CGFloat in [0.01, 0.125, 0.35, 0.75, 1, 1.5, 4] {
                        for point in centers {
                            let fit = fittedFrame(pixels: pixels, zoom: zoom, area: area, scale: scale, center: point)
                            try checkFrame(fit, area: area, scale: scale)
                            try check(fit.width >= 160, "minimum width \(fit)")
                            let second = fittedFrame(pixels: pixels, zoom: zoom, area: area, scale: scale,
                                                     center: CGPoint(x: fit.midX, y: fit.midY))
                            try check(fit == second, "fit drift \(fit) -> \(second)")
                        }
                    }
                }
            }
        }
    }

    private static func resizing() throws {
        try check(ResizeHandle.inset == 4, "resize inset")
        for length: CGFloat in [0, 1, 7, 7.999, 8] {
            try check(ResizeHandle.zones(in: CGRect(x: 3, y: 4, width: length, height: 50)).isEmpty, "tiny width")
            try check(ResizeHandle.zones(in: CGRect(x: 3, y: 4, width: 50, height: length)).isEmpty, "tiny height")
        }
        let testBounds = CGRect(x: -3, y: 5, width: 8.125, height: 8.125)
        let zones = ResizeHandle.zones(in: testBounds)
        try check(zones.count == 8, "missing resize directions")
        for (i, entry) in zones.enumerated() {
            try check(testBounds.contains(entry.1) && !entry.1.isEmpty, "invalid zone")
            for other in zones.dropFirst(i + 1) {
                try check(entry.0 != other.0 && entry.1.intersection(other.1).isEmpty, "overlapping resize zones")
            }
        }
        let offsets: [CGFloat] = [-2400, -301.375, -74, -0.25, 0, 0.375, 11.75, 320.1, 2600]
        for (handle, _) in zones {
            func anchor(_ frame: CGRect) -> CGPoint {
                CGPoint(x: frame.midX - handle.x * frame.width / 2, y: frame.midY - handle.y * frame.height / 2)
            }
            for aspect in aspects {
                for width: CGFloat in [160, 161, 237.125, 319.5, 640.25, 900] {
                    for area in screens {
                        let frame = CGRect(x: area.midX + 0.125 - width / 2, y: area.midY - width / aspect / 2,
                                           width: width, height: width / aspect)
                        for scale in scales {
                            for dx in offsets {
                                for dy in offsets {
                                    let moved = handle.resized(frame, delta: CGPoint(x: dx, y: dy),
                                                               aspect: aspect, area: area, scale: scale)
                                    try checkFrame(moved, area: area, scale: scale)
                                    let errorX = abs(anchor(frame).x - anchor(moved).x) * scale
                                    let errorY = abs(anchor(frame).y - anchor(moved).y) * scale
                                    try check(max(errorX, errorY) <= 0.5, "anchor \(handle) \(errorX),\(errorY)")
                                    try check(moved.width >= 160, "undersized drag \(moved)")
                                    try check(abs(moved.width / aspect - moved.height) * scale <= 1,
                                              "aspect drift \(moved) @\(scale) \(aspect)")
                                }
                            }
                        }
                    }
                }
                for width: CGFloat in [160, 161, 641] {
                    let fit = fittedFrame(pixels: CGSize(width: width, height: width / aspect),
                                          area: screens[0], scale: 1, center: CGPoint(x: -1000, y: 0))
                    let other = handle.resized(fit, delta: .zero, aspect: aspect, area: screens[0], scale: 2)
                    try check(other == fit, "1x to 2x drag start moved \(fit) -> \(other)")
                }
                for scale in scales {
                    let area = screens[0]
                    for point in [CGPoint(x: area.minX - 270, y: area.minY - 235),
                                  CGPoint(x: area.maxX - 10, y: area.maxY - 10)] {
                        let outside = CGRect(origin: point, size: CGSize(width: 480, height: 480 / aspect))
                        for delta in [CGPoint.zero, CGPoint(x: 1100, y: -800)] {
                            let recovered = handle.resized(outside, delta: delta, aspect: aspect, area: area, scale: scale)
                            try checkFrame(recovered, area: area, scale: scale)
                            try check(recovered.width >= 160, "offscreen recovery collapsed")
                        }
                    }
                }
            }
        }
        let start = CGRect(x: -900, y: -200, width: 320, height: 180)
        let projected = ResizeHandle(x: 1, y: 1).resized(start, delta: CGPoint(x: 16, y: 9),
                                                       aspect: 16 / 9, area: screens[0], scale: 2)
        try check(projected == CGRect(x: -900, y: -200, width: 336, height: 189), "projection")
    }

    private static func mapping() throws {
        let box = CGRect(x: -10, y: 60, width: 200, height: 200)
        try check(videoPosition(CGPoint(x: 90, y: 109.99), in: box, aspect: 2) == nil, "letterbox click")
        try check(videoPosition(CGPoint(x: 90, y: 210.01), in: box, aspect: 2) == nil, "upper bar click")
        try check(videoPosition(CGPoint(x: 39, y: 160), in: box, aspect: 0.5) == nil, "pillarbox click")
        try check(videoPosition(CGPoint(x: 141, y: 160), in: box, aspect: 0.5) == nil, "right bar click")
        try check(videoPosition(CGPoint(x: -10, y: 210), in: box, aspect: 2) == .zero, "top-left endpoint")
        try check(videoPosition(CGPoint(x: 190, y: 110), in: box, aspect: 2) == CGPoint(x: 1, y: 1), "bottom right")
        try check(videoPosition(CGPoint(x: -100, y: 300), in: box, aspect: 2, clampToBounds: true) == .zero, "drag out")
        try check(videoPosition(CGPoint(x: 300, y: 0), in: box, aspect: 2, clampToBounds: true) == CGPoint(x: 1, y: 1),
                  "release out")
        try check(videoPosition(.zero, in: .zero, aspect: 1) == nil, "zero bounds")
        try check(videoPosition(.zero, in: box, aspect: .nan, clampToBounds: true) == nil, "invalid aspect")
        let bounds = CGRect(x: -55.25, y: 7.75, width: 640, height: 360)
        try check(videoViewport(in: bounds, magnifiedAt: nil) == bounds, "unmagnified")
        let center = CGPoint(x: 0.5, y: 0.5)
        let zoomed = videoViewport(in: bounds, magnifiedAt: center)
        try check(zoomed == bounds.insetBy(dx: -320, dy: -180), "default zoom")
        let shifted = videoViewport(in: bounds, magnifiedAt: center, pan: CGPoint(x: 13, y: -20))
        try check(shifted == zoomed.offsetBy(dx: 13, dy: -20), "pan must use view points")
        let edge = videoViewport(in: bounds, magnifiedAt: center, pan: CGPoint(x: 5000, y: -5000))
        try check(edge.minX == bounds.minX && edge.maxY == bounds.maxY, "pan did not reach the correct edges")
        for anchor in [CGPoint.zero, center, CGPoint(x: 0.27, y: 0.813), CGPoint(x: 1, y: 1)] {
            for scale: CGFloat in [1, 1.5, 2, 3, 4] {
                for pan in [CGPoint.zero, CGPoint(x: 15.6, y: -7.225), CGPoint(x: 9000, y: -9000),
                            CGPoint(x: -9000, y: 9000)] {
                    let view = videoViewport(in: bounds, magnifiedAt: anchor, scale: scale, pan: pan)
                    try check(view.contains(bounds), "exposed exterior \(view)")
                    try check(view.width == bounds.width * scale && view.height == bounds.height * scale, "zoom scale")
                    if pan == .zero {
                        let p = CGPoint(x: bounds.minX + bounds.width * anchor.x, y: bounds.minY + bounds.height * anchor.y)
                        let fixed = videoPosition(p, in: view, aspect: 16 / 9)
                        try check(abs((fixed?.x ?? -2) - anchor.x) < 1e-12 &&
                                  abs((fixed?.y ?? -2) - (1 - anchor.y)) < 1e-12, "anchor moved")
                    }
                    for aspect in aspects + [2.35] {
                        let height = min(view.height, view.width / aspect)
                        let width = aspect * height
                        for t: CGFloat in [0.023, 0.33, 0.5, 0.872] {
                            let p = CGPoint(x: view.midX + (t - 0.5) * width, y: view.midY + (0.5 - t) * height)
                            let position = videoPosition(p, in: view, aspect: aspect)
                            try check(abs((position?.x ?? -2) - t) < 1e-12 && abs((position?.y ?? -2) - t) < 1e-12,
                                      "inverse map \(t), \(String(describing: position))")
                        }
                    }
                }
            }
        }
    }

    private static func devices() throws {
        func device(_ id: String, _ model: String = "UVC Camera VendorID_13407 ProductID_8497",
                    name: String = "USB3 Video", external: Bool = true, video: Bool = true) -> CaptureDeviceDescriptor {
            CaptureDeviceDescriptor(uniqueID: id, localizedName: name, modelID: model, isExternal: external, isVideo: video)
        }
        let a = device("a", name: "Renamed capture card"), b = device("b", "VID_345F&PID_2131")
        let rejected = [
            device("builtIn", name: "FaceTime HD Camera", external: false),
            device("phone", "Continuity Camera", name: "iPhone"),
            device("phone2", name: "iPhone", external: false),
            device("usb", "VendorID_123 ProductID_456"),
            device("audio", video: false), device(""), device("unknown", ""),
            device("long", "VendorID_13407 ProductID_84970"),
            device("short", "VendorID_13407 ProductID_2131"),
            device("prefix", "NotVendorID_13407 ProductID_8497"),
            device("missing", "VendorID_13407"), device("hex", "345f:21310"),
            device("conflict", "VID_345f PID_2131 VID_1111 PID_2222")
        ]
        let select = CaptureDeviceSelection.selectDevice
        try check(select([], nil) == .noneFound, "empty device list")
        try check(select(rejected, "usb") == .noneFound, "binding bypassed device filter")
        for candidate in [a, b, device("c", "vEnDoRiD_0x345F pRoDuCtId_0X2131"),
                          device("d", "345f:2131"), device("e", "VendorID_345F ProductID_2131")] {
            try check(select(rejected + [candidate], nil) == .selected(candidate), "valid device \(candidate.modelID)")
        }
        try check(select([b, a], nil) == .ambiguous([a, b]), "silently selected one of two")
        try check(select([b, a], "gone") == .ambiguous([a, b]), "missing binding with two candidates")
        try check(select([a, b], "b") == .selected(b), "ignored binding")
        try check(select([b], "a") == .boundDeviceMissing([b]), "replaced missing binding")
        try check(select([], "a") == .noneFound, "no devices after unplug")
        try check(!CaptureDeviceSelection.isActiveDisconnect(uniqueID: b.uniqueID, activeDeviceUniqueID: a.uniqueID),
                  "unplugging a second matching unit stopped capture")
        try check(CaptureDeviceSelection.isActiveDisconnect(uniqueID: a.uniqueID, activeDeviceUniqueID: a.uniqueID),
                  "active unplug ignored")
        try check(!CaptureDeviceSelection.isActiveDisconnect(uniqueID: a.uniqueID, activeDeviceUniqueID: nil), "no active unit")
    }

    private static func videoPairing() throws {
        func video(_ id: String?, _ generation: UInt64, _ state: CaptureState = .live(CGSize(width: 1280, height: 720)))
            -> CaptureSnapshot {
            CaptureSnapshot(state: state, generation: generation, activeDeviceUniqueID: id, message: "")
        }
        let first = video("A", 1), other = video("B", 2), back = video("A", 3)
        var pairs = VideoSerialPairing(saved: [:])
        pairs.observe(first)
        try check(pairs.path(for: first) == nil && !pairs.matches(first, activePath: "/dev/old"),
                  "legacy unpaired serial path authorized")
        guard let choice = VideoSerialPairing.Choice(video: first, path: "/dev/one") else {
            throw Failure(description: "could not offer port for live video")
        }
        try check(pairs.confirm(choice, for: first) && pairs.matches(first, activePath: "/dev/one"),
                  "explicit pairing not accepted")
        for state: CaptureState in [.waitingForFirstFrame, .permissionDenied, .waitingForDevice, .stalled, .interrupted] {
            let offline = video("A", 2, state)
            pairs.observe(offline)
            try check(pairs.path(for: offline) == nil && VideoSerialPairing.Choice(video: offline, path: "/dev/one") == nil,
                      "offline selection or auto-connect \(state)")
        }
        pairs.observe(other)
        try check(!pairs.confirm(choice, for: other) && pairs.path(for: other) == nil &&
                  !pairs.matches(other, activePath: "/dev/one"), "stale menu accepted for a different device")
        pairs.observe(back)
        try check(pairs.matches(back, activePath: "/dev/one") && !pairs.confirm(choice, for: back),
                  "hot reconnect lost binding or accepted an old menu generation")
        pairs.observe(other)
        guard let second = VideoSerialPairing.Choice(video: other, path: "/dev/two") else {
            throw Failure(description: "no second choice")
        }
        try check(pairs.confirm(second, for: other) && !pairs.matches(other, activePath: "/dev/one") &&
                  pairs.matches(other, activePath: "/dev/two"), "old descriptor authorized during port switch")
        var relaunched = VideoSerialPairing(saved: pairs.saved)
        relaunched.observe(back)
        try check(relaunched.path(for: back) == "/dev/one", "first mapping overwritten")
        relaunched.observe(other)
        try check(relaunched.path(for: other) == "/dev/two" &&
                  !relaunched.matches(video(nil, 4), activePath: nil), "saved mapping or missing identifiers")
    }

    private static func formats() throws {
        func format(_ id: Int, _ code: String = "yuvs", _ fps: Double = 60, _ width: Int = 1920,
                    _ height: Int = 1080, duration: Double? = nil) -> CaptureFormatCandidate {
            CaptureFormatCandidate(id: id, width: width, height: height, fourCC: code,
                                   minFrameDurationSeconds: duration ?? (1 / fps), maxFrameRate: fps)
        }
        func best(_ input: [CaptureFormatCandidate]) -> CaptureFormatCandidate? {
            CapturePolicy.selectBestFormat(from: input)
        }
        let fallbacks = [format(1, "yuvs", 60, 1280, 720), format(2, "420v", 30, 1024, 768),
                         format(3, "2vuy", 30, 1920, 1200), format(4, "BGRA", 30, 2560, 1440),
                         format(5, "dmb1", 30, 3840, 2160)]
        for only in fallbacks { try check(best([only]) == only, "fallback \(only.width)x\(only.height)") }
        try check(best(fallbacks) == fallbacks[2], "nearest resolution")
        try check(CapturePolicy.selectBestFormat(from: fallbacks, preferredWidth: 1280, preferredHeight: 720) == fallbacks[0],
                  "custom target")
        let raw = format(6, "YUY2"), mjpeg = format(7, "dmb1", 30), slow = format(8, "YUY2", 5)
        let slideshow = format(20, "420v", 0.4)
        try check(best([slideshow, fallbacks[0]]) == fallbacks[0] &&
                  best([fallbacks[0], format(21, duration: 2.5)]) == fallbacks[0],
                  "1080p at 0.4 fps outranked 720p60")
        try check(best([slideshow]) == slideshow && best([slow, fallbacks[0]]) == slow,
                  "sub-5 fps fallback or exact 5 fps tier lost")
        let ntsc = format(9, "420f", 60_000 / 1001), compressed60 = format(10, "MJPG")
        try check(best([raw, mjpeg]) == raw, "60 fps YUY2 vs 30 fps MJPEG")
        try check(best([slow, mjpeg]) == mjpeg, "USB2 needs MJPEG for 30 fps")
        try check(best([compressed60, ntsc, mjpeg]) == ntsc, "59.94 tier")
        try check(best([format(11, "420v", 30), compressed60]) == compressed60, "rate before compression")
        for code in ["420v", "420f", "2vuy", "yuvs", "BGRA"] {
            let native = format(12, code, 30_000 / 1001)
            try check(best([mjpeg, native]) == native, "native 29.97 fps \(code)")
        }
        let invalid = [format(13, "dmb1", 0), format(14, "yuvs", .nan), format(15, "2vuy", .infinity),
                       format(16, duration: 0), format(17, duration: .nan), format(18, "yuvs", 60, 640, 480)]
        try check(best([]) == nil && best(invalid) == nil, "no usable rates")
        try check(best(invalid + [mjpeg]) == mjpeg, "invalid timing outranked valid mode")
        let tie = format(19, "420v")
        var modes = [ntsc, compressed60, tie, raw, mjpeg, fallbacks[2]]
        func permute(_ index: Int) throws {
            if index == modes.count {
                try check(best(modes) == raw, "input order changed the chosen mode")
                return
            }
            for i in index..<modes.count {
                modes.swapAt(i, index)
                try permute(index + 1)
                modes.swapAt(i, index)
            }
        }
        try permute(0)
    }

    private static func negotiatedDuration() throws {
        var machine = CaptureHealthMachine()
        let id = machine.beginAttempt()
        machine.handle(.permissionGranted, generation: id, at: 0)
        machine.setExpectedFrameDuration(seconds: 2.5)
        machine.handle(.configured, generation: id, at: 0)
        try check(!machine.handle(.watchdog, generation: id, at: 3_000_000_000), "slow first frame timed out")
        machine.handle(.firstFrame(CGSize(width: 1280, height: 720)), generation: id, at: 4_000_000_000)
        try check(!machine.handle(.watchdog, generation: id, at: 16_499_999_999) &&
                  machine.handle(.watchdog, generation: id, at: 16_500_000_000) && machine.state == .stalled,
                  "watchdog should wait for five negotiated frame intervals")
        let next = machine.beginAttempt()
        try check(machine.stallTimeoutNs == 2_000_000_000, "duration carried across devices")
        machine.handle(.permissionGranted, generation: next, at: 0)
        for duration in [Double.nan, .infinity, -1, 0, 1.0 / 60] {
            machine.setExpectedFrameDuration(seconds: duration)
            try check(machine.stallTimeoutNs == 2_000_000_000, "unsafe watchdog for \(duration)")
        }
    }

    private static func liveDelivery() throws {
        let signal = CaptureLiveSignal()
        var events: [Bool] = []
        func publish(_ state: CaptureState, _ id: String? = nil, generation: UInt64 = 1) -> CaptureSnapshot {
            let value = CaptureSnapshot(state: state, generation: generation, activeDeviceUniqueID: id, message: "")
            signal.publish(value) { events.append($0) }
            return value
        }
        let waiting = publish(.waitingForFirstFrame, "A")
        var enabled = 0
        _ = signal.whileLive(waiting) { enabled += 1 }
        _ = publish(.permissionDenied)
        _ = publish(.waitingForDevice)
        try check(events.isEmpty && enabled == 0, "video authorized before first frame")
        let state = CaptureState.live(CGSize(width: 1280, height: 720))
        for failure: CaptureState in [.stalled, .disconnected("lost"), .interrupted, .stopped] {
            events.removeAll()
            let live = publish(state, "A")
            _ = publish(state, "A")
            try check(signal.whileLive(live) { enabled += 1 } && events == [true], "duplicate or missing live change")
            _ = publish(failure)
            try check(events == [true, false] && !signal.whileLive(live) { enabled += 1 },
                      "stale main-queue callback re-authorized \(failure)")
        }
        let old = publish(state, "A")
        _ = publish(.configuring, generation: 2)
        _ = publish(state, "A", generation: 2)
        try check(!signal.whileLive(old) { enabled += 1 } && enabled == 4, "reused permission across generations")
        events.removeAll()
        _ = publish(state, "B", generation: 3)
        try check(events == [false, true], "live-to-live device switch did not synchronously revoke old stream")
        let noID = publish(state, nil, generation: 4)
        try check(!signal.whileLive(noID) { enabled += 1 } && events.last == false, "unidentified stream authorized")
    }

    private static func health() throws {
        let second: UInt64 = 1_000_000_000
        let t: UInt64 = 100 * second
        let size = CGSize(width: 1920, height: 1080), changed = CGSize(width: 1280, height: 720)
        var machine = CaptureHealthMachine()
        func send(_ event: CaptureHealthMachine.Event, _ generation: UInt64, _ now: UInt64) -> Bool {
            machine.handle(event, generation: generation, at: now)
        }
        func ready(_ now: UInt64) throws -> UInt64 {
            let generation = machine.beginAttempt()
            try check(machine.state == .waitingForPermission && machine.retryAt == nil, "new generation")
            try check(send(.permissionGranted, generation, now) && machine.state == .configuring, "permission")
            try check(send(.configured, generation, now) && machine.state == .waitingForFirstFrame, "configure")
            return generation
        }
        let first = try ready(t)
        try check(!send(.frameHeartbeat, first, t + 2 * second), "heartbeat cannot replace first frame")
        try check(!send(.watchdog, first, t + 3 * second - 1), "early first-frame timeout")
        try check(send(.watchdog, first, t + 3 * second) && machine.state == .stalled, "missing first frame")
        try check(!send(.firstFrame(size), first, t + 3 * second + 1), "retired output restored online")
        let live = try ready(t + 4 * second)
        try check(live > first && !send(.firstFrame(size), first, t + 4 * second), "stale first frame")
        try check(!send(.firstFrame(size), live, t + 4 * second - 1), "pre-configuration buffer")
        try check(!send(.firstFrame(.zero), live, t + 4 * second), "invalid dimensions")
        try check(send(.firstFrame(size), live, t + 4 * second) && machine.state == .live(size), "first frame")
        for n: UInt64 in 5...20 {
            try check(!send(.frameHeartbeat, live, t + n * second), "heartbeat republished state")
            try check(!send(.watchdog, live, t + n * second) && machine.state == .live(size), "static image stalled")
        }
        try check(!send(.frameHeartbeat, first, t + 21 * second), "old generation heartbeat")
        try check(!send(.watchdog, live, t + 22 * second - 1), "early stall")
        try check(send(.watchdog, live, t + 22 * second) && machine.state == .stalled, "frozen image stayed live")
        try check(machine.retryAt == t + 22 * second + second / 2, "live should reset backoff")
        let again = try ready(t + 23 * second)
        try check(!send(.formatChanged(changed), live, t + 23 * second), "late old format")
        try check(send(.firstFrame(size), again, t + 23 * second) && machine.state == .live(size), "same-size restart")
        try check(send(.formatChanged(changed), again, t + 24 * second) && machine.state == .live(changed), "format")
        try check(!send(.formatChanged(size), again, t + 23 * second), "out-of-order format")
        try check(!send(.watchdog, again, t + 25 * second), "format change did not refresh clock")
        try check(send(.interrupted, again, t + 25 * second) && machine.retryAt == nil, "interruption")
        try check(!send(.firstFrame(size), again, t + 26 * second) && machine.state == .interrupted, "interrupted frame")
        let awake = try ready(t + 27 * second)
        try check(!send(.disconnected("old"), again, t + 28 * second), "stale disconnect")
        try check(send(.disconnected("lost"), awake, t + 28 * second) && machine.state == .disconnected("lost"), "lost")
        try check(!send(.disconnected("again"), awake, t + 29 * second), "duplicate retry")
        machine.stop()
        try check(!machine.retryDue(generation: awake, at: UInt64.max), "old retry after stop")

        var now = t + 30 * second
        for delay: UInt64 in [second / 2, second, 2 * second, 4 * second, 8 * second, 8 * second] {
            let generation = machine.beginAttempt()
            try check(send(.permissionGranted, generation, now), "authorization retry")
            try check(send(.deviceMissing, generation, now) && machine.state == .waitingForDevice, "no device")
            try check(machine.retryAt == now + delay, "backoff \(delay)")
            try check(!machine.retryDue(generation: generation, at: now + delay - 1), "early retry")
            now += delay
            try check(machine.retryDue(generation: generation, at: now), "missed retry")
        }
        let denied = machine.beginAttempt()
        try check(send(.permissionDenied, denied, now) && machine.state == .permissionDenied, "permission denied")
        try check(!send(.watchdog, denied, UInt64.max) && !send(.interrupted, denied, UInt64.max), "auto retry denied")
        try check(!send(.permissionGranted, denied, UInt64.max) && machine.retryAt == nil, "late grant revived capture")
        let last = try ready(now + second)
        try check(send(.firstFrame(size), last, now + second), "explicit restart")
        machine.stop()
        for generation in [last, machine.generation] {
            try check(!send(.firstFrame(size), generation, UInt64.max), "stopped frame")
            try check(!send(.permissionGranted, generation, UInt64.max), "stopped authorization")
            try check(!send(.disconnected("late"), generation, UInt64.max), "stopped disconnect")
            try check(!machine.retryDue(generation: generation, at: UInt64.max), "stopped retry")
        }
        try check(machine.state == .stopped, "stop resurrected")
    }
}
