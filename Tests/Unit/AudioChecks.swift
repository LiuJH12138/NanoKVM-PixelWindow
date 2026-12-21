import Foundation

enum AudioChecks {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    private static func check(_ ok: Bool, _ message: String) throws {
        if !ok { throw Failure(description: "AudioChecks: " + message) }
    }

    static func runAll() throws {
        func device(_ id: String, _ model: String, external: Bool = true) -> AudioDeviceDescriptor {
            AudioDeviceDescriptor(uniqueID: id, localizedName: "USB3 HDMI NanoKVM Digital Audio 345f:2131",
                                  modelID: model, isExternal: external)
        }
        let a = device("a", "VID_345f&PID_2131")
        let b = device("b", "USB Audio VendorID_13407 ProductID_8497")
        let mic = device("mic", "Generic audio")
        let invalid = [mic, device("x", "NotVID_345f&PID_2131"), device("x", "345f:21310"),
                       device("x", "USB3 Digital Audio:345F:21310"), device("x", "USB3 Digital Audio: 345F:2131"),
                       device("x", "VID_1111:345F:2131"), device("x", "BlackHole2ch_ModelUID_IFLYREC"),
                       device("x", "X345f:2131"), device("x", "VID_345F"), device("x", "PID_2131"),
                       device("x", "VID_13407 PID_2131"), device("x", "VID_345f PID_2131 VID_1234"),
                       device("x", "345f:2131", external: false), device("", "345f:2131")]
        try check(invalid.allSatisfy { !$0.looksLikeNanoKVM }, "name or partial ID accepted")
        try check([a, b, device("c", "345F:2131"), device("d", "VID_0x345F PID_0x2131"),
                   device("e", "USB3 Digital Audio:345F:2131")].allSatisfy(\.looksLikeNanoKVM),
                  "exact VID/PID rejected")
        let choose = AudioDeviceDecision.select
        try check(choose([], nil) == .noDevice && choose(invalid, nil) == .noDevice, "fallback to microphone")
        try check(choose([b, mic], nil) == .selected(b) && choose([a, b], nil) == .ambiguous, "auto selection")
        try check(choose([a, b], "a") == .selected(a), "binding ignored")
        try check(choose([b, mic], "a") == .boundDeviceMissing && choose([], "a") == .boundDeviceMissing,
                  "unplug fell back to another input")
        try check(choose([mic, a], "mic") == .selected(mic), "explicit choice ignored")
        for bits in 0..<64 {
            let mute = AudioPlaybackPolicy.shouldMute(onlyWhenActive: bits & 1 != 0, appActive: bits & 2 != 0,
                      hidden: bits & 4 != 0, keyWindow: bits & 8 != 0, visible: bits & 16 != 0, minimized: bits & 32 != 0)
            try check(mute == (bits & 1 != 0 && bits != 27), "window policy \(bits)")
        }
        var policy = AudioPlaybackPolicy()
        try check(policy.outputVolume == 0, "audible before first policy update")
        policy.temporarilyMuted = false
        for (value, expected): (Float, Float) in [(.nan, 0), (.infinity, 0), (-1, 0), (1.1, 1), (0.25, 0.25)] {
            policy.volume = value
            try check(policy.outputVolume == expected, "volume clamp")
        }
    }
}
