@preconcurrency import AVFoundation
import CoreAudio
import Foundation

enum AudioMonitorState: Equatable {
    case off
    case requestingPermission
    case permissionDenied
    case noDevice, ambiguous, boundDeviceMissing, starting, interrupted
    case active(deviceName: String, muted: Bool)
    case failed(String)

    var isRunning: Bool {
        if case .active = self { return true }
        return false
    }

    var summary: String {
        switch self {
        case .off: return "音频监听已关闭"
        case .requestingPermission: return "正在请求麦克风权限…"
        case .permissionDenied: return "请在系统设置「隐私与安全性 → 麦克风」中允许访问"
        case .noDevice: return "未识别到 NanoKVM 音频，请手动选择输入设备"
        case .ambiguous: return "发现多个 NanoKVM 音频设备，请手动选择"
        case .boundDeviceMissing: return "已绑定的音频设备已断开，等待接回"
        case .starting: return "正在启动音频监听…"
        case .interrupted: return "音频监听已中断"
        case .active(let name, let muted): return muted ? "音频已静音 · \(name)" : "音频监听中 · \(name)"
        case .failed(let reason): return "音频异常 · \(reason)"
        }
    }
}

enum AudioStreamEvent {
    case started, interrupted, resumed, stopped, failed(String)
}

@MainActor
protocol AudioPlayback: AnyObject {
    var volume: Float { get set }
    func stop()
}

@MainActor
protocol AudioBackend: AnyObject {
    var boundID: String? { get set }
    func authorize(_ completion: @escaping @MainActor (Bool) -> Void)
    func devices() -> [AudioDeviceDescriptor]
    func open(_ device: AudioDeviceDescriptor, event: @escaping @MainActor (AudioStreamEvent) -> Void) -> AudioPlayback?
}

/// Main-actor ownership keeps permission, focus and device events ordered.
/// Only the blocking AVFoundation session operations run on the audio queue.
@MainActor
final class AudioMonitor {
    private let backend: AudioBackend
    private var playback: AudioPlayback?
    private var selected: AudioDeviceDescriptor?
    private var generation: UInt64 = 0
    private var policy = AudioPlaybackPolicy()
    private var observers: [NSObjectProtocol] = []
    private(set) var desiredEnabled = false
    private(set) var state: AudioMonitorState = .off
    var onStateChanged: ((AudioMonitorState) -> Void)?
    var shouldMute: (() -> Bool)?
    var selectedDeviceUniqueID: String? { backend.boundID }

    init(backend: AudioBackend? = nil) {
        self.backend = backend ?? SystemAudioBackend()
        guard backend == nil else { return }
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                guard let device = note.object as? AVCaptureDevice else { return }
                let disconnected = name == AVCaptureDevice.wasDisconnectedNotification ? device.uniqueID : nil
                let isAudio = device.hasMediaType(.audio)
                DispatchQueue.main.async { [weak self] in
                    guard let self, isAudio || (disconnected != nil && self.selected?.uniqueID == disconnected) else { return }
                    self.devicesChanged(disconnected: disconnected)
                }
            }
            observers.append(token)
        }
    }

    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    func availableDevices() -> [AudioDeviceDescriptor] {
        backend.devices().sorted { lhs, rhs in
            if lhs.looksLikeNanoKVM != rhs.looksLikeNanoKVM { return lhs.looksLikeNanoKVM }
            if lhs.isExternal != rhs.isExternal { return lhs.isExternal }
            return lhs.localizedName.localizedCaseInsensitiveCompare(rhs.localizedName) == .orderedAscending
        }
    }

    func setEnabled(_ enable: Bool) {
        guard desiredEnabled != enable else { return }
        desiredEnabled = enable
        if enable { startAttempt() }
        else { tearDown(); publish(.off) }
    }

    func stop() { setEnabled(false) }

    func setVolume(_ value: Float) {
        policy.volume = value
        applyVolume()
    }

    func setTemporarilyMuted(_ muted: Bool) {
        policy.temporarilyMuted = muted
        applyVolume()
    }

    func selectDevice(uniqueID: String?) {
        backend.boundID = uniqueID
        if desiredEnabled { startAttempt() }
    }

    private func tearDown() {
        generation += 1
        playback?.volume = 0
        playback?.stop()
        playback = nil
        selected = nil
    }

    private func startAttempt() {
        tearDown()
        let attempt = generation
        publish(.requestingPermission)
        backend.authorize { [weak self] granted in
            guard let self, self.desiredEnabled, self.generation == attempt else { return }
            guard granted else { self.publish(.permissionDenied); return }
            self.configure(self.choice())
        }
    }

    private func choice(excluding id: String? = nil) -> AudioDeviceDecision {
        AudioDeviceDecision.select(backend.devices().filter { $0.uniqueID != id }, boundID: backend.boundID)
    }

    func devicesChanged(disconnected: String? = nil) {
        guard desiredEnabled, state != .requestingPermission, state != .permissionDenied else { return }
        let decision = choice(excluding: disconnected)
        if case .selected(let device) = decision, selected == device, playback != nil { return }
        tearDown()
        configure(decision)
    }

    private func configure(_ decision: AudioDeviceDecision) {
        switch decision {
        case .noDevice: publish(.noDevice)
        case .ambiguous: publish(.ambiguous)
        case .boundDeviceMissing: publish(.boundDeviceMissing)
        case .selected(let device):
            let attempt = generation
            publish(.starting)
            selected = device
            playback = backend.open(device) { [weak self] event in
                guard let self, self.desiredEnabled, self.generation == attempt else { return }
                switch event {
                case .started:
                    guard self.state == .starting else { return }
                    if self.choice() != .selected(device) { self.devicesChanged(); return }
                    if let shouldMute = self.shouldMute { self.policy.temporarilyMuted = shouldMute() }
                    self.applyVolume(started: true)
                case .interrupted:
                    self.playback?.volume = 0
                    self.publish(.interrupted)
                case .resumed:
                    if self.state == .interrupted { self.startAttempt() }
                case .failed(let reason): self.fail(reason)
                case .stopped:
                    if self.state != .interrupted { self.fail("音频监听意外停止") }
                }
            }
            if playback == nil { fail("无法打开所选音频设备") }
        }
    }

    private func fail(_ reason: String) {
        tearDown()
        if backend.boundID != nil && choice() == .boundDeviceMissing { publish(.boundDeviceMissing) }
        else { publish(.failed(reason)) }
    }

    private func applyVolume(started: Bool = false) {
        guard started || state.isRunning, let playback, let selected else { return }
        playback.volume = policy.outputVolume
        publish(.active(deviceName: selected.localizedName, muted: policy.outputVolume == 0))
    }

    private func publish(_ newState: AudioMonitorState) {
        guard state != newState else { return }
        state = newState
        onStateChanged?(newState)
    }
}

@MainActor
private final class SystemAudioBackend: AudioBackend {
    private static let deviceKey = "audioDeviceUniqueID"
    private let queue = DispatchQueue(label: "local.nanokvm.audio")
    private var inputs: [AVCaptureDevice] = []

    var boundID: String? {
        get { UserDefaults.standard.string(forKey: Self.deviceKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.deviceKey) }
    }

    func authorize(_ completion: @escaping @MainActor (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default: completion(false)
        }
    }

    private func describe(_ device: AVCaptureDevice) -> AudioDeviceDescriptor {
        AudioDeviceDescriptor(uniqueID: device.uniqueID, localizedName: device.localizedName, modelID: device.modelID,
                              isExternal: device.deviceType == .external || device.transportType == Int32(kAudioDeviceTransportTypeUSB))
    }

    func devices() -> [AudioDeviceDescriptor] {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return [] }
        inputs = AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .microphone], mediaType: .audio,
                                                   position: .unspecified).devices.filter { $0.isConnected && !$0.uniqueID.isEmpty }
        return inputs.map(describe)
    }

    func open(_ device: AudioDeviceDescriptor, event: @escaping @MainActor (AudioStreamEvent) -> Void) -> AudioPlayback? {
        guard let input = inputs.first(where: { $0.isConnected && describe($0) == device }) else { return nil }
        return AudioStream(device: input, queue: queue, event: event)
    }
}

/// Each attempt owns its own session and observers. The output stays silent
/// until the main actor has checked both the generation and current window.
@MainActor
private final class AudioStream: AudioPlayback {
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioPreviewOutput()
    private let queue: DispatchQueue
    private var startWork: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []
    var volume: Float {
        get { output.volume }
        set { output.volume = newValue }
    }

    init(device: AVCaptureDevice, queue: DispatchQueue, event: @escaping @MainActor (AudioStreamEvent) -> Void) {
        self.queue = queue
        output.volume = 0
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification,
                     AVCaptureSession.interruptionEndedNotification, AVCaptureSession.didStopRunningNotification] {
            let token = NotificationCenter.default.addObserver(forName: name, object: session, queue: nil) { note in
                let reason = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription
                DispatchQueue.main.async {
                    switch name {
                    case AVCaptureSession.wasInterruptedNotification: event(.interrupted)
                    case AVCaptureSession.interruptionEndedNotification: event(.resumed)
                    case AVCaptureSession.didStopRunningNotification: event(.stopped)
                    default: event(.failed(reason ?? "音频采集异常"))
                    }
                }
            }
            observers.append(token)
        }
        let start = DispatchWorkItem { [session, output] in
            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard device.isConnected, session.canAddInput(input) else {
                    DispatchQueue.main.async { event(.failed("无法连接音频输入")) }
                    return
                }
                session.addInput(input)
                guard session.canAddOutput(output) else {
                    DispatchQueue.main.async { event(.failed("无法建立音频输出")) }
                    return
                }
                session.addOutput(output)
                session.startRunning()
                let running = session.isRunning && device.isConnected
                DispatchQueue.main.async { event(running ? .started : .failed("音频监听未能启动")) }
            } catch {
                DispatchQueue.main.async { event(.failed(error.localizedDescription)) }
            }
        }
        startWork = start
        queue.async(execute: start)
    }

    func stop() {
        startWork?.cancel()
        startWork = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        queue.async { [session] in
            if session.isRunning || !session.inputs.isEmpty { session.stopRunning() }
        }
    }
}
