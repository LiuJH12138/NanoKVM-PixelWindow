/// Exercise the actual monitor and policy without prompting for microphone
/// access, touching user defaults or opening any system audio device.
@MainActor
enum AudioLifecycleChecks {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    private static func check(_ ok: Bool, _ message: String, line: Int = #line) throws {
        if !ok { throw Failure(description: "AudioLifecycleChecks:\(line) \(message)") }
    }

    private final class Playback: AudioPlayback {
        let id: String
        let event: @MainActor (AudioStreamEvent) -> Void
        var levels: [Float] = []
        var volume: Float = 0 { didSet { levels.append(volume) } }
        var stopped = false
        func stop() { stopped = true }

        init(_ id: String, _ event: @escaping @MainActor (AudioStreamEvent) -> Void) {
            self.id = id
            self.event = event
        }
    }

    private final class Backend: AudioBackend {
        var boundID: String?
        var connected: [AudioDeviceDescriptor] = []
        var permissions: [@MainActor (Bool) -> Void] = []
        var streams: [Playback] = []
        func devices() -> [AudioDeviceDescriptor] { connected }
        func authorize(_ completion: @escaping @MainActor (Bool) -> Void) { permissions.append(completion) }
        func open(_ device: AudioDeviceDescriptor,
                  event: @escaping @MainActor (AudioStreamEvent) -> Void) -> AudioPlayback? {
            let stream = Playback(device.uniqueID, event)
            streams.append(stream)
            return stream
        }
    }

    static func runAll() throws {
        let a = AudioDeviceDescriptor(uniqueID: "a", localizedName: "A", modelID: "345f:2131", isExternal: true)
        let b = AudioDeviceDescriptor(uniqueID: "b", localizedName: "B", modelID: "345f:2131", isExternal: true)
        let mic = AudioDeviceDescriptor(uniqueID: "mic", localizedName: "USB3 HDMI", modelID: "", isExternal: true)
        let backend = Backend()
        let monitor = AudioMonitor(backend: backend)
        var background = false
        monitor.shouldMute = { background }
        func toggle() { monitor.setEnabled(!monitor.desiredEnabled) }
        func turnOff(_ state: AudioMonitorState) throws {
            try check(monitor.state == state && monitor.desiredEnabled, "switch did not reflect intent \(state)")
            toggle()
            try check(monitor.state == .off && !monitor.desiredEnabled, "could not disable \(state)")
        }
        toggle()
        try turnOff(.requestingPermission)
        toggle()
        backend.permissions.removeFirst()(true)
        try check(monitor.state == .requestingPermission && backend.streams.isEmpty, "late permission")
        backend.permissions.removeFirst()(false)
        try turnOff(.permissionDenied)
        backend.connected = [mic]
        toggle()
        backend.permissions.removeFirst()(true)
        try turnOff(.noDevice)
        backend.connected = [a, b, mic]
        toggle()
        backend.permissions.removeFirst()(true)
        try turnOff(.ambiguous)
        monitor.selectDevice(uniqueID: "a")
        backend.connected = [mic, b]
        toggle()
        backend.permissions.removeFirst()(true)
        try turnOff(.boundDeviceMissing)
        try check(backend.streams.isEmpty, "opened unauthorized input")
        print("PASS audio permission generations, ambiguous and missing devices, immediate disable")

        backend.connected = [a, b, mic]
        monitor.setTemporarilyMuted(false)
        monitor.setVolume(0.5)
        toggle()
        background = true
        backend.permissions.removeFirst()(true)
        let first = backend.streams.last!
        first.event(.started)
        try check(first.id == "a" && first.levels == [0] && monitor.state == .active(deviceName: "A", muted: true),
                  "leaked audio during authorization")
        background = false
        monitor.setTemporarilyMuted(false)
        try check(first.volume == 0.5 && monitor.state == .active(deviceName: "A", muted: false), "focus recovery")
        monitor.setVolume(0.25)
        try check(first.volume == 0.25, "live volume")
        backend.connected = [b, mic]
        monitor.devicesChanged(disconnected: "a")
        try check(first.stopped && first.volume == 0 && monitor.state == .boundDeviceMissing &&
                  backend.streams.count == 1 && monitor.desiredEnabled, "unplug fallback")
        first.event(.started)
        first.event(.failed("late"))
        try check(monitor.state == .boundDeviceMissing, "retired stream revived")
        backend.connected.append(a)
        background = true
        monitor.devicesChanged()
        let second = backend.streams.last!
        second.event(.started)
        try check(second !== first && second.id == "a" && second.levels == [0], "unmuted on reconnect")
        second.event(.interrupted)
        monitor.setTemporarilyMuted(false)
        second.event(.stopped)
        try check(second.volume == 0 && monitor.state == .interrupted, "interrupted session unmuted")
        second.event(.resumed)
        backend.permissions.removeFirst()(true)
        let third = backend.streams.last!
        third.event(.started)
        second.event(.failed("late"))
        try check(third !== second && third.volume == 0 && monitor.state.isRunning, "stale interruption")
        third.event(.failed("runtime"))
        try check(third.stopped, "failed session still running")
        try turnOff(.failed("runtime"))
        toggle()
        backend.permissions.removeFirst()(true)
        let last = backend.streams.last!
        try turnOff(.starting)
        last.event(.started)
        monitor.devicesChanged()
        try check(monitor.state == .off && last.stopped && last.volume == 0, "late start after shutdown")
        print("PASS bound audio replug, startup mute, live volume, interruption, runtime failure and late start")
    }
}
