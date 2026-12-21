struct AudioDeviceDescriptor: Equatable {
    let uniqueID: String
    let localizedName: String
    let modelID: String
    let isExternal: Bool

    var looksLikeNanoKVM: Bool {
        isExternal && !uniqueID.isEmpty && NanoKVMHardware.matches(modelID)
    }
}

enum AudioDeviceDecision: Equatable {
    case selected(AudioDeviceDescriptor)
    case noDevice, ambiguous, boundDeviceMissing

    static func select(_ devices: [AudioDeviceDescriptor], boundID: String?) -> Self {
        if let boundID {
            guard !boundID.isEmpty, let match = devices.first(where: { $0.uniqueID == boundID }) else {
                return .boundDeviceMissing
            }
            return .selected(match)
        }
        let candidates = devices.filter(\.looksLikeNanoKVM)
        guard let first = candidates.first else { return .noDevice }
        return candidates.count == 1 ? .selected(first) : .ambiguous
    }
}

struct AudioPlaybackPolicy {
    var temporarilyMuted = true
    var volume: Float = 0.85

    var outputVolume: Float {
        temporarilyMuted || !volume.isFinite || volume <= 0.001 ? 0 : min(1, volume)
    }

    static func shouldMute(onlyWhenActive: Bool, appActive: Bool, hidden: Bool, keyWindow: Bool,
                           visible: Bool, minimized: Bool) -> Bool {
        onlyWhenActive && (!appActive || hidden || !keyWindow || !visible || minimized)
    }
}
