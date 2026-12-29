import Foundation

struct CaptureDeviceDescriptor: Equatable {
    let uniqueID: String
    let localizedName: String
    let modelID: String
    let isExternal: Bool
    let isVideo: Bool

    var isNanoKVM: Bool {
        isExternal && isVideo && !uniqueID.isEmpty && NanoKVMHardware.matches(modelID)
    }
}

enum NanoKVMHardware {
    static func matches(_ modelID: String) -> Bool {
        // UVC reports decimal VendorID/ProductID. USB notation uses hex for BOTH
        // fields, including the all-numeric PID 2131. CoreAudio USB audio devices
        // report "<ProductName>:<HexVID>:<HexPID>" (e.g. "USB3 Digital Audio:345F:2131").
        // Never match a partial ID.
        let lowered = modelID.lowercased()
        let fields = lowered.split { $0.isWhitespace || "_:=&;,".contains($0) }
        func hexPair(_ vendor: Substring, _ product: Substring) -> Bool {
            (vendor == "345f" || vendor == "0x345f") && (product == "2131" || product == "0x2131")
        }
        let vendors = fields.indices.filter { fields[$0] == "vendorid" || fields[$0] == "vid" }
        let products = fields.indices.filter { fields[$0] == "productid" || fields[$0] == "pid" }
        if !vendors.isEmpty || !products.isEmpty {
            guard vendors.count == 1, products.count == 1,
                  vendors[0] + 1 < fields.count, products[0] + 1 < fields.count else { return false }
            let vendor = fields[vendors[0] + 1], product = fields[products[0] + 1]
            return (vendor == "13407" && product == "8497") || hexPair(vendor, product)
        }
        let colonParts = lowered.split(separator: ":", omittingEmptySubsequences: false)
        if colonParts.count >= 2 {
            let vid = colonParts[colonParts.count - 2]
            let pid = colonParts[colonParts.count - 1]
            if !vid.contains(where: \.isWhitespace), !pid.contains(where: \.isWhitespace) {
                return hexPair(vid, pid)
            }
        }
        return false
    }
}

enum CaptureDeviceDecision: Equatable {
    case noneFound
    case selected(CaptureDeviceDescriptor)
    case ambiguous([CaptureDeviceDescriptor])
    case boundDeviceMissing([CaptureDeviceDescriptor])
}

enum CaptureDeviceSelection {
    static func candidates(from devices: [CaptureDeviceDescriptor]) -> [CaptureDeviceDescriptor] {
        devices.filter(\.isNanoKVM).sorted { $0.uniqueID < $1.uniqueID }
    }

    static func selectDevice(from devices: [CaptureDeviceDescriptor], savedUniqueID: String?) -> CaptureDeviceDecision {
        let matches = candidates(from: devices)
        guard let only = matches.first else { return .noneFound }
        if let savedUniqueID, let bound = matches.first(where: { $0.uniqueID == savedUniqueID }) {
            return .selected(bound)
        }
        guard matches.count == 1 else { return .ambiguous(matches) }
        return savedUniqueID == nil ? .selected(only) : .boundDeviceMissing(matches)
    }

    static func isActiveDisconnect(uniqueID: String, activeDeviceUniqueID: String?) -> Bool {
        !uniqueID.isEmpty && uniqueID == activeDeviceUniqueID
    }
}

struct CaptureFormatCandidate: Equatable {
    let id: Int
    let width: Int
    let height: Int
    let fourCC: String
    let minFrameDurationSeconds: Double
    let maxFrameRate: Double
}

enum CapturePolicy {
    private static let uncompressed: Set<String> = ["420v", "420f", "2vuy", "yuvs", "bgra", "yuy2", "uyvy"]

    static func selectBestFormat(from formats: [CaptureFormatCandidate], preferredWidth: Int = 1920,
                                 preferredHeight: Int = 1080) -> CaptureFormatCandidate? {
        guard preferredWidth > 0, preferredHeight > 0 else { return nil }
        // Keep sub-5 fps modes as a last resort only. NTSC 59.94 and 29.97
        // belong to the 60 and 30 fps tiers.
        func rank(_ format: CaptureFormatCandidate) -> (Int, Double, Double, Int, Double, Int) {
            let dx = Double(format.width) - Double(preferredWidth)
            let dy = Double(format.height) - Double(preferredHeight)
            let fps = min(format.maxFrameRate, 1 / format.minFrameDurationSeconds)
            let tier = fps >= 59.9 ? 60 : (fps >= 29.9 ? 30 : fps)
            let native = uncompressed.contains(format.fourCC.lowercased())
            return (fps < 5 ? 1 : 0, dx * dx + dy * dy, -tier, native ? 0 : 1, -fps, format.id)
        }
        return formats.lazy.filter {
            $0.width > 0 && $0.height >= min(720, preferredHeight) &&
            $0.minFrameDurationSeconds.isFinite && $0.minFrameDurationSeconds > 0 &&
            $0.maxFrameRate.isFinite && $0.maxFrameRate > 0
        }.min { rank($0) < rank($1) }
    }
}

struct CaptureMetrics: Equatable {
    let width: Int
    let height: Int
    let fps: Double
    let negotiatedFPS: Double
    let fourCC: String

    init(width: Int, height: Int, fps: Double, negotiatedFPS: Double = 0, fourCC: String) {
        self.width = width
        self.height = height
        self.fps = fps
        self.negotiatedFPS = negotiatedFPS
        self.fourCC = fourCC
    }

    var displayRateText: String {
        if negotiatedFPS >= 1 { return "\(Int(negotiatedFPS.rounded())) Hz" }
        if fps >= 1 { return "\(Int(fps.rounded())) fps" }
        return "—"
    }

    var summary: String {
        let codec = fourCC.isEmpty ? "" : " · \(fourCC.uppercased())"
        return "\(width)×\(height) · \(displayRateText)\(codec)"
    }
}

/// Sliding-window frame rate estimator using monotonic nanosecond timestamps.
struct FrameRateTracker: Equatable {
    private var timestamps: [UInt64] = []
    private let windowNs: UInt64 = 1_000_000_000

    mutating func reset() {
        timestamps.removeAll(keepingCapacity: true)
    }

    @discardableResult
    mutating func record(at now: UInt64) -> Double {
        if let last = timestamps.last, now < last {
            timestamps.removeAll(keepingCapacity: true)
        }
        timestamps.append(now)
        let cutoff = now > windowNs ? now - windowNs : 0
        while timestamps.count > 2 && timestamps[0] < cutoff {
            timestamps.removeFirst()
        }
        return currentFPS
    }

    var currentFPS: Double {
        guard timestamps.count >= 2, let first = timestamps.first, let last = timestamps.last, last > first else {
            return 0
        }
        let elapsedSeconds = Double(last - first) / 1_000_000_000.0
        guard elapsedSeconds > 0 else { return 0 }
        return Double(timestamps.count - 1) / elapsedSeconds
    }
}

enum CaptureState: Equatable {
    case waitingForPermission
    case permissionDenied
    case waitingForDevice
    case configuring
    case waitingForFirstFrame
    case live(CGSize)
    case stalled
    case interrupted
    case disconnected(String)
    case stopped
}

struct CaptureSnapshot: Equatable {
    let state: CaptureState
    let generation: UInt64
    let activeDeviceUniqueID: String?
    let message: String

    var size: CGSize? {
        if case .live(let size) = state { return size }
        return nil
    }
    var isLive: Bool { size != nil }
}

/// Time is monotonic uptime in nanoseconds. One generation owns a permission
/// request, an output, its observers, and its retry. Only beginAttempt may restart.
struct CaptureHealthMachine {
    enum Event {
        case permissionGranted, permissionDenied, deviceMissing, configured
        case firstFrame(CGSize), formatChanged(CGSize), frameHeartbeat, watchdog
        case interrupted, disconnected(String)
    }

    private(set) var generation: UInt64 = 0
    private(set) var state: CaptureState = .stopped
    private(set) var retryAt: UInt64?
    let defaultStallTimeoutNs: UInt64
    private(set) var stallTimeoutNs: UInt64
    private var frameTime: UInt64 = 0
    private static let initialDelay: UInt64 = 500_000_000
    private var delay = initialDelay

    init(defaultStallTimeoutNs: UInt64 = 2_000_000_000) {
        let clamped = max(2_000_000_000, defaultStallTimeoutNs)
        self.defaultStallTimeoutNs = clamped
        self.stallTimeoutNs = clamped
    }

    @discardableResult
    mutating func beginAttempt() -> UInt64 {
        generation += 1
        state = .waitingForPermission
        retryAt = nil
        stallTimeoutNs = defaultStallTimeoutNs
        return generation
    }

    mutating func setExpectedFrameDuration(seconds: Double) {
        guard seconds.isFinite, seconds > 0,
              let duration = UInt64(exactly: (seconds * 1_000_000_000).rounded(.up)) else { return }
        stallTimeoutNs = max(defaultStallTimeoutNs, min(duration, UInt64.max / 5) * 5)
    }

    mutating func stop() {
        generation += 1
        state = .stopped
        retryAt = nil
        delay = Self.initialDelay
    }

    func retryDue(generation: UInt64, at now: UInt64) -> Bool {
        guard self.generation == generation, let retryAt else { return false }
        return now >= retryAt
    }

    private mutating func retry(_ failure: CaptureState, at now: UInt64) {
        state = failure
        retryAt = min(now, UInt64.max - delay) + delay
        delay = min(8_000_000_000, delay * 2)
    }

    /// Returns true only when there is a new state to publish. A heartbeat updates
    /// the clock without forcing layout or any other work on the main thread.
    @discardableResult
    mutating func handle(_ event: Event, generation: UInt64, at now: UInt64) -> Bool {
        guard generation == self.generation, state != .stopped, state != .permissionDenied else { return false }
        let previous = state
        switch (event, state) {
        case (.permissionGranted, .waitingForPermission):
            state = .configuring
        case (.permissionDenied, .waitingForPermission):
            state = .permissionDenied
        case (.deviceMissing, .configuring):
            retry(.waitingForDevice, at: now)
        case (.configured, .configuring):
            frameTime = now
            state = .waitingForFirstFrame
        case (.firstFrame(let size), .waitingForFirstFrame), (.formatChanged(let size), .live):
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
                  now >= frameTime else { return false }
            frameTime = now
            delay = Self.initialDelay
            state = .live(size)
        case (.frameHeartbeat, .live):
            frameTime = max(frameTime, now)
        case (.watchdog, .waitingForFirstFrame), (.watchdog, .live):
            let timeout = state == .waitingForFirstFrame ? max(3_000_000_000, stallTimeoutNs) : stallTimeoutNs
            if now >= frameTime, now - frameTime >= timeout { retry(.stalled, at: now) }
        case (.disconnected(let reason), .configuring), (.disconnected(let reason), .waitingForFirstFrame),
             (.disconnected(let reason), .live), (.disconnected(let reason), .interrupted):
            retry(.disconnected(reason), at: now)
        case (.interrupted, _):
            retryAt = nil
            state = .interrupted
        default:
            return false
        }
        return previous != state
    }
}
