import CoreGraphics

struct VideoSource: Equatable {
    let deviceID: String
    let videoGeneration: UInt64

    init?(_ video: CaptureSnapshot) {
        guard video.isLive, let id = video.activeDeviceUniqueID, !id.isEmpty else { return nil }
        deviceID = id
        videoGeneration = video.generation
    }
}

/// Only a user freeze survives finishing or cancelling a region selection.
struct ScreenSession {
    struct Frame {
        let source: VideoSource
        let image: CGImage
    }

    struct OCRRequest: Equatable {
        let source: VideoSource
        let ocrGeneration: UInt64
        let changeCount: Int
    }

    struct FrameRequest: Equatable {
        let source: VideoSource
        let id: UInt64
        let selection: OCRRequest?
    }

    private enum State {
        case live
        case freezing(FrameRequest)
        case userFrozen(Frame)
        case selectingOCR(Frame, OCRRequest, previousFreeze: Frame?)
    }

    private var state: State = .live
    private var frameGeneration: UInt64 = 0
    private var ocrGeneration: UInt64 = 0

    var pause: InputRoutingState? {
        switch state {
        case .live: return nil
        case .freezing(let request): return request.selection == nil ? .frozen : .selectingRegion
        case .userFrozen: return .frozen
        case .selectingOCR: return .selectingRegion
        }
    }

    var image: CGImage? {
        switch state {
        case .live, .freezing: return nil
        case .userFrozen(let frame), .selectingOCR(let frame, _, _): return frame.image
        }
    }

    var canStartOCR: Bool {
        switch state {
        case .live, .userFrozen: return true
        case .freezing, .selectingOCR: return false
        }
    }

    mutating func beginFreeze(_ source: VideoSource, selection: OCRRequest? = nil) -> FrameRequest? {
        guard case .live = state else { return nil }
        frameGeneration += 1
        let request = FrameRequest(source: source, id: frameGeneration, selection: selection)
        state = .freezing(request)
        return request
    }

    mutating func receive(_ image: CGImage?, for request: FrameRequest) -> Bool {
        guard case .freezing(let current) = state, current == request else { return false }
        guard let image else { state = .live; return true }
        let frame = Frame(source: request.source, image: image)
        if let selection = request.selection {
            state = .selectingOCR(frame, selection, previousFreeze: nil)
        } else {
            state = .userFrozen(frame)
        }
        return true
    }

    mutating func resume() {
        if pause == .frozen { state = .live }
    }

    mutating func beginOCR(_ source: VideoSource, changeCount: Int) -> OCRRequest {
        ocrGeneration += 1
        return OCRRequest(source: source, ocrGeneration: ocrGeneration, changeCount: changeCount)
    }

    func accepts(_ request: OCRRequest, video: CaptureSnapshot, exiting: Bool) -> Bool {
        !exiting && request.ocrGeneration == ocrGeneration && request.source == VideoSource(video)
    }

    mutating func beginSelection(_ request: OCRRequest) -> FrameRequest? {
        guard request.ocrGeneration == ocrGeneration else { return nil }
        if case .userFrozen(let frame) = state, frame.source == request.source {
            state = .selectingOCR(frame, request, previousFreeze: frame)
            return nil
        }
        return beginFreeze(request.source, selection: request)
    }

    mutating func endSelection(cancel: Bool) -> (Frame, OCRRequest)? {
        guard pause == .selectingRegion else { return nil }
        if cancel { ocrGeneration += 1 }
        guard case .selectingOCR(let frame, let request, let previous) = state else {
            state = .live
            return nil
        }
        state = previous.map(State.userFrozen) ?? .live
        return cancel ? nil : (frame, request)
    }

    mutating func invalidate() {
        ocrGeneration += 1
        state = .live
    }
}
