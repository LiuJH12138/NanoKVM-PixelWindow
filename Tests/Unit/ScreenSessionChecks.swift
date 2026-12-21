import AppKit

enum ScreenSessionChecks {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    private static func check(_ ok: Bool, _ message: String) throws {
        if !ok { throw Failure(description: message) }
    }

    @MainActor static func runAll() throws {
        let image = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        func snapshot(_ device: String?, _ generation: UInt64) -> CaptureSnapshot {
            CaptureSnapshot(state: device == nil ? .stalled : .live(CGSize(width: 8, height: 8)),
                            generation: generation, activeDeviceUniqueID: device, message: "")
        }
        let live = snapshot("a", 1)
        let source = VideoSource(live)!
        var screen = ScreenSession()
        let cancelled = screen.beginFreeze(source)!
        try check(screen.pause == .frozen && screen.image == nil, "forwarding while waiting")
        screen.resume()
        let freeze = screen.beginFreeze(source)!
        try check(!screen.receive(image, for: cancelled) && screen.image == nil, "cancelled callback won race")
        try check(screen.receive(image, for: freeze) && screen.image === image, "freeze")
        for cancel in [true, false] {
            let request = screen.beginOCR(source, changeCount: 10)
            _ = screen.beginSelection(request)
            try check(screen.pause == .selectingRegion && screen.image === image, "selection did not reuse freeze")
            let result = screen.endSelection(cancel: cancel)
            try check((result != nil) != cancel && screen.pause == .frozen && screen.image === image, "lost explicit freeze")
            try check(screen.accepts(request, video: live, exiting: false) != cancel, "cancelled OCR still accepted")
        }
        screen.resume()
        let first = screen.beginOCR(source, changeCount: 10)
        let pending = screen.beginSelection(first)!
        try check(screen.pause == .selectingRegion, "waiting selection not paused")
        _ = screen.endSelection(cancel: true)
        try check(!screen.receive(image, for: pending) && screen.pause == nil, "late selection")
        let second = screen.beginOCR(source, changeCount: 12)
        try check(!screen.accepts(first, video: live, exiting: false) &&
                  !screen.accepts(second, video: live, exiting: true), "superseded or exiting")
        for changed in [snapshot("b", 1), snapshot("a", 2), snapshot(nil, 1)] {
            let pending = screen.beginFreeze(source)!
            try check(!screen.accepts(second, video: changed, exiting: false), "wrong stream")
            screen.invalidate()
            try check(!screen.receive(image, for: pending) && screen.image == nil, "late stale frame")
            let freeze = screen.beginFreeze(source)!
            _ = screen.receive(image, for: freeze)
            let request = screen.beginOCR(source, changeCount: 12)
            _ = screen.beginSelection(request)
            screen.invalidate()
            try check(screen.pause == nil && screen.image == nil && screen.endSelection(cancel: false) == nil &&
                      !screen.accepts(request, video: live, exiting: false), "old device retained")
        }
        let failure = screen.beginFreeze(source)!
        try check(screen.receive(nil, for: failure) && screen.pause == nil, "freeze failure blocked forever")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        let old = screen.beginOCR(source, changeCount: board.changeCount)
        board.clearContents()
        board.setString("more recent", forType: .string)
        try check(ScreenTools.copyOCR("old", to: board, ifUnchanged: old.changeCount) == .changed &&
                  board.string(forType: .string) == "more recent", "overwrote newer clipboard")
        let current = screen.beginOCR(source, changeCount: board.changeCount)
        try check(!screen.accepts(old, video: live, exiting: false), "newer OCR race")
        try check(ScreenTools.copyOCR("recognized", to: board, ifUnchanged: current.changeCount) == .copied &&
                  board.string(forType: .string) == "recognized", "unchanged clipboard")
    }
}
