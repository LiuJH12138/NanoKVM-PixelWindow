import AppKit
import AVFoundation
import CoreImage
import CoreMedia
import ImageIO

/// Publish on the capture queue before posting to the main queue. A live callback
/// already running on main must not re-enable HID after capture has revoked it.
final class CaptureLiveSignal {
    private let lock = NSLock()
    private var live: CaptureSnapshot?

    func publish(_ snapshot: CaptureSnapshot, onChange: ((Bool) -> Void)?) {
        let next = snapshot.isLive && snapshot.activeDeviceUniqueID?.isEmpty == false ? snapshot : nil
        let previous = lock.withLock {
            let previous = live
            live = next
            return previous
        }
        guard previous?.generation != next?.generation ||
              previous?.activeDeviceUniqueID != next?.activeDeviceUniqueID else { return }
        if previous != nil { onChange?(false) }
        if next != nil { onChange?(true) }
    }

    @discardableResult
    func whileLive(_ snapshot: CaptureSnapshot, perform: () -> Void) -> Bool {
        lock.withLock {
            guard snapshot.isLive, let live, let id = snapshot.activeDeviceUniqueID,
                  id == live.activeDeviceUniqueID, snapshot.generation == live.generation else { return false }
            perform()
            return true
        }
    }
}

/// A stable preview session with replaceable inputs, outputs and observers.
/// Install callbacks before start. Only onLiveChanged runs on captureQueue.
final class Capture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    var onSnapshot: ((CaptureSnapshot) -> Void)?
    var onSize: ((CGSize) -> Void)?
    var onLiveChanged: ((Bool) -> Void)?
    var onMetrics: ((CaptureMetrics?) -> Void)?
    let liveSignal = CaptureLiveSignal()
    private var deliveredSize: CGSize?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private static let bindingKey = "captureDeviceUniqueID"
    var selectedDeviceUniqueID: String? { UserDefaults.standard.string(forKey: Self.bindingKey) }

    // All lifecycle and health state belongs to captureQueue.
    private let captureQueue = DispatchQueue(label: "local.nanokvm.capture")
    private var health = CaptureHealthMachine()
    private var activeDeviceUniqueID: String?
    private var sleeping = false
    private var watchdog: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    private var pendingLive: DispatchWorkItem?

    // Access these fields only on sampleQueue. Never synchronously call back
    // into captureQueue from the delegate: teardown waits for sampleQueue to drain.
    private let sampleQueue = DispatchQueue(label: "local.nanokvm.frames")
    private weak var sampleOutput: AVCaptureOutput?
    private var sampleGeneration: UInt64 = 0
    private var sampleSize: CGSize?
    private var frameRate = FrameRateTracker()
    private var negotiatedFPS: Double = 0
    private var lastMetricsPublish: UInt64 = 0
    private var lastHeartbeatDispatch: UInt64 = 0
    private var nextFrameRequestID: UInt64 = 1
    private var pendingFrameRequests: [UInt64: (CGImage?) -> Void] = [:]

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(connected(_:)),
                                               name: AVCaptureDevice.wasConnectedNotification, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep(_:)), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
    }

    deinit {
        watchdog?.cancel()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func start() {
        captureQueue.async {
            guard self.health.state == .stopped else { return }
            self.beginAttempt()
        }
    }

    func stop() {
        captureQueue.async {
            self.health.stop()
            self.publish()
            self.tearDown()
        }
    }

    func reconnect() {
        captureQueue.async {
            guard self.health.state != .stopped else { return }
            self.beginAttempt()
        }
    }

    /// Capture the next native full-resolution frame without retaining AVFoundation pixel buffers.
    func captureCurrentFrame(timeoutSeconds: TimeInterval = 0.6, completion: @escaping (CGImage?) -> Void) {
        sampleQueue.async {
            guard self.sampleOutput != nil else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let id = self.nextFrameRequestID
            self.nextFrameRequestID &+= 1
            self.pendingFrameRequests[id] = completion
            self.sampleQueue.asyncAfter(deadline: .now() + max(0.1, timeoutSeconds)) { [weak self] in
                guard let self, let handler = self.pendingFrameRequests.removeValue(forKey: id) else { return }
                DispatchQueue.main.async { handler(nil) }
            }
        }
    }

    func availableDevices() -> [CaptureDeviceDescriptor] {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return [] }
        return CaptureDeviceSelection.candidates(from: Self.discover().map(Self.describe))
    }

    func selectDevice(uniqueID: String) {
        guard !uniqueID.isEmpty else { return }
        captureQueue.async {
            // The menu contains filtered candidates. If the selected one was
            // just unplugged, keep that binding and report it missing instead
            // of silently retaining the previous stream and its HID pairing.
            UserDefaults.standard.set(uniqueID, forKey: Self.bindingKey)
            if self.health.state != .stopped { self.beginAttempt() }
        }
    }

    private static func discover() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified)
            .devices.filter(\.isConnected)
    }

    private static func describe(_ device: AVCaptureDevice) -> CaptureDeviceDescriptor {
        CaptureDeviceDescriptor(uniqueID: device.uniqueID, localizedName: device.localizedName, modelID: device.modelID,
                                isExternal: device.deviceType == .external && !device.isContinuityCamera,
                                isVideo: device.hasMediaType(.video))
    }

    private func beginAttempt() {
        guard !sleeping else { return }
        let generation = health.beginAttempt()
        publish()
        tearDown()
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            permission(true, generation: generation)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
                self?.captureQueue.async { [weak self] in self?.permission(allowed, generation: generation) }
            }
        default:
            permission(false, generation: generation)
        }
    }

    private func permission(_ allowed: Bool, generation: UInt64) {
        let event: CaptureHealthMachine.Event = allowed ? .permissionGranted : .permissionDenied
        guard health.handle(event, generation: generation, at: DispatchTime.now().uptimeNanoseconds) else { return }
        publish()
        guard allowed else { return }
        let devices = Self.discover()
        let decision = CaptureDeviceSelection.selectDevice(from: devices.map(Self.describe),
                                                           savedUniqueID: selectedDeviceUniqueID)
        switch decision {
        case .noneFound:
            receive(.deviceMissing, generation: generation)
        case .ambiguous:
            receive(.deviceMissing, generation: generation, detail: "发现多台 NanoKVM，请在菜单中选择视频设备。")
        case .boundDeviceMissing:
            receive(.deviceMissing, generation: generation, detail: "已绑定的 NanoKVM 未连接，请接回或手动选择设备。")
        case .selected(let descriptor):
            guard let device = devices.first(where: { $0.isConnected && Self.describe($0) == descriptor }) else {
                receive(.deviceMissing, generation: generation)
                return
            }
            activeDeviceUniqueID = device.uniqueID
            observeAttempt(generation)
            do {
                let output = try configure(device)
                session.startRunning()
                guard session.isRunning, device.isConnected else {
                    receive(.disconnected("无法启动视频采集。"), generation: generation)
                    return
                }
                // macOS can renegotiate the active format at startRunning.
                applyBestFormat(to: device)
                // Do not throttle AVCaptureConnection.videoMinFrameDuration on macOS:
                // throttling the data output connection can force CoreMediaIO to renegotiate
                // the hardware capture device itself down to 20 Hz, tripling visual latency.
                // Instead, keep the device at full frame rate and software-throttle heartbeats in captureOutput.
                let durations = [device.activeVideoMinFrameDuration.seconds, device.activeVideoMaxFrameDuration.seconds]
                let deviceMinSeconds = device.activeVideoMinFrameDuration.seconds
                let negotiated = (deviceMinSeconds.isFinite && deviceMinSeconds > 0) ? (1.0 / deviceMinSeconds) : 0
                health.setExpectedFrameDuration(seconds: durations.filter { $0.isFinite && $0 > 0 }.max() ?? 0)
                receive(.configured, generation: generation)
                // Discard startup buffers negotiated before the final mode was applied.
                sampleQueue.sync {
                    sampleOutput = output
                    sampleGeneration = generation
                    sampleSize = nil
                    negotiatedFPS = negotiated
                    lastHeartbeatDispatch = 0
                }
                startWatchdog(generation)
            } catch {
                receive(.disconnected(error.localizedDescription), generation: generation)
            }
        }
    }

    private func configure(_ device: AVCaptureDevice) throws -> AVCaptureVideoDataOutput {
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [:]
        session.beginConfiguration()
        var complete = false
        defer {
            if !complete { removeConnections() }
            session.commitConfiguration()
        }
        guard session.canAddInput(input) else {
            throw NSError(domain: "NanoKVM", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法打开采集卡，请检查设备占用。"])
        }
        session.addInput(input)
        guard session.canAddOutput(output) else {
            throw NSError(domain: "NanoKVM", code: 4, userInfo: [NSLocalizedDescriptionKey: "无法连接视频输出。"])
        }
        session.addOutput(output)
        applyBestFormat(to: device)
        output.setSampleBufferDelegate(self, queue: sampleQueue)
        complete = true
        return output
    }

    private func applyBestFormat(to device: AVCaptureDevice) {
        // A missing range or a failed lock leaves the negotiated mode intact.
        do { try device.lockForConfiguration() } catch { return }
        defer { device.unlockForConfiguration() }
        guard device.isConnected else { return }
        let formats = device.formats
        let candidates = formats.enumerated().compactMap { index, format -> CaptureFormatCandidate? in
            guard let rate = Self.fastestRange(format) else { return nil }
            let desc = format.formatDescription
            let dimensions = CMVideoFormatDescriptionGetDimensions(desc)
            let code = CMFormatDescriptionGetMediaSubType(desc)
            let fourCC = withUnsafeBytes(of: code.bigEndian) { String(decoding: $0, as: UTF8.self) }
            return CaptureFormatCandidate(id: index, width: Int(dimensions.width), height: Int(dimensions.height),
                                          fourCC: fourCC, minFrameDurationSeconds: rate.minFrameDuration.seconds,
                                          maxFrameRate: rate.maxFrameRate)
        }
        guard let choice = CapturePolicy.selectBestFormat(from: candidates) else { return }
        let format = formats[choice.id]
        if device.activeFormat != format { device.activeFormat = format }
        guard let range = Self.fastestRange(format) else { return }
        if #available(macOS 15, *), device.isAutoVideoFrameRateEnabled { return }
        let duration = range.minFrameDuration
        if device.activeVideoMinFrameDuration != duration { device.activeVideoMinFrameDuration = duration }
        if device.activeVideoMaxFrameDuration != duration { device.activeVideoMaxFrameDuration = duration }
    }

    private static func fastestRange(_ format: AVCaptureDevice.Format) -> AVFrameRateRange? {
        format.videoSupportedFrameRateRanges.filter {
            $0.maxFrameRate.isFinite && $0.maxFrameRate > 0 &&
            $0.minFrameDuration.seconds.isFinite && $0.minFrameDuration.seconds > 0
        }.max { $0.maxFrameRate < $1.maxFrameRate }
    }

    private func removeConnections() {
        session.outputs.forEach { session.removeOutput($0) }
        session.inputs.forEach { session.removeInput($0) }
    }

    private func tearDown() {
        watchdog?.cancel()
        watchdog = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        activeDeviceUniqueID = nil
        for case let output as AVCaptureVideoDataOutput in session.outputs {
            output.setSampleBufferDelegate(nil, queue: nil)
        }
        // An interrupted session may be temporarily non-running but still have a
        // deferred start request. Cancel it before reusing the preview session.
        if session.isRunning || !session.inputs.isEmpty { session.stopRunning() }
        if !session.inputs.isEmpty || !session.outputs.isEmpty {
            session.beginConfiguration()
            removeConnections()
            session.commitConfiguration()
        }
        sampleQueue.sync {
            sampleOutput = nil
            sampleGeneration = 0
            sampleSize = nil
            frameRate.reset()
            negotiatedFPS = 0
            lastMetricsPublish = 0
            lastHeartbeatDispatch = 0
            let pending = Array(pendingFrameRequests.values)
            pendingFrameRequests.removeAll()
            for handler in pending {
                DispatchQueue.main.async { handler(nil) }
            }
        }
        DispatchQueue.main.async { [weak self] in self?.onMetrics?(nil) }
    }

    static func decodeFrame(_ sample: CMSampleBuffer, context: CIContext) -> CGImage? {
        guard CMSampleBufferDataIsReady(sample) else { return nil }
        if let buffer = CMSampleBufferGetImageBuffer(sample) {
            let image = CIImage(cvImageBuffer: buffer)
            return context.createCGImage(image, from: image.extent)
        }
        // Native MJPEG output can be split across non-contiguous CMBlockBuffer segments.
        // Own the bytes independently of AVFoundation's buffer pool.
        guard let buffer = CMSampleBufferGetDataBuffer(sample), CMSampleBufferGetNumSamples(sample) == 1 else { return nil }
        let size = CMBlockBufferGetDataLength(buffer)
        guard size > 0, size <= 64 * 1024 * 1024 else { return nil }
        var data = Data(count: size)
        let status = data.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(buffer, atOffset: 0, dataLength: size, destination: bytes.baseAddress!)
        }
        // ImageIO may return a complete-looking image even when the final JPEG
        // marker was lost. Capture devices can pad frames after that marker.
        guard status == noErr, data.starts(with: [0xff, 0xd8]),
              data.range(of: Data([0xff, 0xd9]), options: .backwards) != nil,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        return image
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard output === sampleOutput, CMSampleBufferDataIsReady(sample),
              let desc = CMSampleBufferGetFormatDescription(sample) else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let size = CMVideoFormatDescriptionGetPresentationDimensions(desc, usePixelAspectRatio: true, useCleanAperture: true)
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        if !pendingFrameRequests.isEmpty {
            let handlers = Array(pendingFrameRequests.values)
            pendingFrameRequests.removeAll()
            let image = Self.decodeFrame(sample, context: ciContext)
            for handler in handlers {
                DispatchQueue.main.async { handler(image) }
            }
        }
        let fps = frameRate.record(at: now)
        if lastMetricsPublish == 0 || (now > lastMetricsPublish && now - lastMetricsPublish >= 1_000_000_000) {
            lastMetricsPublish = now
            let code = CMFormatDescriptionGetMediaSubType(desc)
            let fourCC = withUnsafeBytes(of: code.bigEndian) { String(decoding: $0, as: UTF8.self) }
            let metrics = CaptureMetrics(width: Int(size.width.rounded()), height: Int(size.height.rounded()),
                                         fps: fps, negotiatedFPS: negotiatedFPS,
                                         fourCC: fourCC.trimmingCharacters(in: .whitespaces))
            DispatchQueue.main.async { [weak self] in self?.onMetrics?(metrics) }
        }
        let event: CaptureHealthMachine.Event
        let shouldDispatchHeartbeat: Bool
        if sampleSize == nil {
            event = .firstFrame(size)
            lastHeartbeatDispatch = now
            shouldDispatchHeartbeat = true
        } else if sampleSize != size {
            event = .formatChanged(size)
            lastHeartbeatDispatch = now
            shouldDispatchHeartbeat = true
        } else {
            event = .frameHeartbeat
            if now >= lastHeartbeatDispatch && now - lastHeartbeatDispatch >= 200_000_000 {
                lastHeartbeatDispatch = now
                shouldDispatchHeartbeat = true
            } else {
                shouldDispatchHeartbeat = false
            }
        }
        sampleSize = size
        if shouldDispatchHeartbeat {
            let generation = sampleGeneration
            captureQueue.async { [weak self] in self?.receive(event, generation: generation, at: now) }
        }
    }

    private func startWatchdog(_ generation: UInt64) {
        let timer = DispatchSource.makeTimerSource(queue: captureQueue)
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.receive(.watchdog, generation: generation) }
        watchdog = timer
        timer.resume()
    }

    private func receive(_ event: CaptureHealthMachine.Event, generation: UInt64,
                         at now: UInt64 = DispatchTime.now().uptimeNanoseconds, detail: String? = nil) {
        guard health.handle(event, generation: generation, at: now) else { return }
        if case .firstFrame = event, let id = activeDeviceUniqueID, selectedDeviceUniqueID == nil {
            // Pin only a proven stream. Hot-unplug must never silently select a second unit.
            UserDefaults.standard.set(id, forKey: Self.bindingKey)
        }
        publish(detail)
        guard let deadline = health.retryAt else { return }
        tearDown()
        captureQueue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: deadline)) { [weak self] in
            guard let self, self.health.retryDue(generation: generation, at: DispatchTime.now().uptimeNanoseconds) else { return }
            self.beginAttempt()
        }
    }

    private func observeAttempt(_ generation: UInt64) {
        let names = [AVCaptureDevice.wasDisconnectedNotification, AVCaptureSession.runtimeErrorNotification,
                     AVCaptureSession.didStopRunningNotification, AVCaptureSession.wasInterruptedNotification,
                     AVCaptureSession.interruptionEndedNotification]
        for name in names {
            let source: AnyObject? = name == AVCaptureDevice.wasDisconnectedNotification ? nil : session
            let token = NotificationCenter.default.addObserver(forName: name, object: source, queue: nil) { [weak self] note in
                let id = (note.object as? AVCaptureDevice)?.uniqueID
                let reason = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription
                self?.captureQueue.async { [weak self] in
                    self?.notice(name, generation: generation, deviceID: id, reason: reason)
                }
            }
            observers.append(token)
        }
    }

    private func notice(_ name: Notification.Name, generation: UInt64, deviceID: String?, reason: String?) {
        guard generation == health.generation, activeDeviceUniqueID != nil, !sleeping else { return }
        switch name {
        case AVCaptureDevice.wasDisconnectedNotification:
            guard let deviceID,
                  CaptureDeviceSelection.isActiveDisconnect(uniqueID: deviceID, activeDeviceUniqueID: activeDeviceUniqueID)
            else { return }
            receive(.disconnected("请接回 NanoKVM 的 Host USB 线。"), generation: generation)
        case AVCaptureSession.runtimeErrorNotification:
            receive(.disconnected(reason ?? "视频采集异常。"), generation: generation)
        case AVCaptureSession.didStopRunningNotification:
            guard health.state != .interrupted, !session.isRunning else { return }
            receive(.disconnected("视频采集意外停止。"), generation: generation)
        case AVCaptureSession.wasInterruptedNotification:
            receive(.interrupted, generation: generation)
        case AVCaptureSession.interruptionEndedNotification:
            if health.state == .interrupted { beginAttempt() }
        default:
            break
        }
    }

    @objc private func connected(_ note: Notification) {
        guard let device = note.object as? AVCaptureDevice else { return }
        let descriptor = Self.describe(device)
        guard descriptor.isNanoKVM else { return }
        captureQueue.async {
            guard self.health.retryAt != nil,
                  self.selectedDeviceUniqueID == nil || self.selectedDeviceUniqueID == descriptor.uniqueID else { return }
            self.beginAttempt()
        }
    }

    @objc private func willSleep(_ note: Notification) {
        captureQueue.async {
            self.sleeping = true
            self.receive(.interrupted, generation: self.health.generation)
            self.tearDown()
        }
    }

    @objc private func didWake(_ note: Notification) {
        captureQueue.async {
            guard self.sleeping else { return }
            self.sleeping = false
            if self.health.state == .interrupted { self.beginAttempt() }
        }
    }

    private func publish(_ detail: String? = nil) {
        let state = health.state
        let message: String
        switch state {
        case .waitingForPermission: message = "正在检查摄像头权限…"
        case .permissionDenied: message = "请在系统设置的「隐私与安全性 → 摄像头」中允许访问，然后手动重连。"
        case .waitingForDevice: message = detail ?? "等待连接 NanoKVM 的 Host USB 线。"
        case .configuring: message = "正在连接视频设备…"
        case .waitingForFirstFrame: message = "正在等待首帧…"
        case .live: message = "画面在线"
        case .stalled: message = "未收到新画面，正在重连…"
        case .interrupted: message = "视频采集已暂停。"
        case .disconnected(let reason): message = reason
        case .stopped: message = "视频采集已停止。"
        }
        let id: String?
        switch state {
        case .waitingForFirstFrame, .live: id = activeDeviceUniqueID
        default: id = nil
        }
        let snapshot = CaptureSnapshot(state: state, generation: health.generation,
                                       activeDeviceUniqueID: id, message: message)
        liveSignal.publish(snapshot, onChange: onLiveChanged)
        // Keep offline notifications in order, but never deliver queued live state
        // from an output already retired while the main queue was busy.
        pendingLive?.cancel()
        let delivery = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if let size = snapshot.size, self.deliveredSize != size {
                self.deliveredSize = size
                self.onSize?(size)
            }
            self.onSnapshot?(snapshot)
        }
        pendingLive = snapshot.isLive ? delivery : nil
        DispatchQueue.main.async(execute: delivery)
    }
}
