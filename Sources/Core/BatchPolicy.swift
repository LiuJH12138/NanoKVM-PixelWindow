import Foundation

struct TransferProblem: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }

    static let disconnected = TransferProblem("原盘已断开，请勿切换至其他同名盘。")
    static let cancelled = TransferProblem("已取消传输。")
}

enum ClipboardLineEndingMode {
    case exactUTF8, legacyWindowsCRLFWithBOM
}

enum ClipboardPayload {
    static func encode(_ text: String, mode: ClipboardLineEndingMode) -> Data {
        guard mode == .legacyWindowsCRLFWithBOM else { return Data(text.utf8) }
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        var bytes = Data(capacity: text.utf8.count + bom.count)
        if !text.utf8.starts(with: bom) { bytes.append(contentsOf: bom) }
        // Work on bytes so CRLF, combining marks and every other scalar stay unambiguous.
        var afterCR = false
        for byte in text.utf8 {
            if byte == 13 || (byte == 10 && !afterCR) {
                bytes.append(13)
                bytes.append(10)
            } else if byte != 10 {
                bytes.append(byte)
            }
            afterCR = byte == 13
        }
        return bytes
    }
}

struct VolumeDescriptor: Equatable {
    let mountPath: String
    let name: String
    let uuid: String?
    let device: UInt64
    let availableBytes: Int64?
    let totalBytes: Int64?

    func isSameMount(as other: VolumeDescriptor) -> Bool {
        mountPath == other.mountPath && device == other.device && uuid?.lowercased() == other.uuid?.lowercased()
    }

    var displayTitle: String {
        var fields = [name, mountPath, totalBytes.map { "容量 \(Self.size($0))" } ?? "容量未知"]
        if let availableBytes { fields.append("可用 \(Self.size(availableBytes))") }
        if uuid?.isEmpty != false { fields.append("无稳定 UUID，重新挂载后需重选") }
        return fields.joined(separator: " · ")
    }

    private static func size(_ bytes: Int64) -> String {
        for (divisor, unit) in [(Int64(1_000_000_000_000), "TB"), (1_000_000_000, "GB"), (1_000_000, "MB")] {
            if bytes >= divisor {
                return "\(bytes / divisor).\((bytes % divisor) * 10 / divisor) \(unit)"
            }
        }
        return "\(bytes) B"
    }
}

enum VolumeDecision: Equatable {
    case selected(VolumeDescriptor)
    case savedNotFound
    case ambiguous([VolumeDescriptor])
    case choose([VolumeDescriptor])
    case noVolumes
}

struct VolumeSelection {
    // Once two mounts have shared an ID, seeing just one of them cannot prove which one it is.
    private var conflicts = Set<String>()
    private let persist: (String?) -> Void
    private(set) var savedUUID: String? {
        didSet { if savedUUID != oldValue { persist(savedUUID) } }
    }

    init(savedUUID: String?, persist: @escaping (String?) -> Void) {
        self.savedUUID = savedUUID
        self.persist = persist
    }

    mutating func observe(_ volumes: [VolumeDescriptor]) {
        var seen = Set<String>()
        for volume in volumes {
            guard let id = volume.uuid?.lowercased(), !id.isEmpty else { continue }
            if !seen.insert(id).inserted { conflicts.insert(id) }
        }
        if isDuplicate(savedUUID) { savedUUID = nil }
    }

    func isDuplicate(_ uuid: String?) -> Bool {
        guard let uuid else { return false }
        return conflicts.contains(uuid.lowercased())
    }

    mutating func remember(_ volume: VolumeDescriptor) {
        let uuid = volume.uuid
        savedUUID = uuid?.isEmpty == false && !isDuplicate(uuid) ? uuid : nil
    }

    static func selectVolume(from volumes: [VolumeDescriptor], currentSelection: VolumeDescriptor?,
                             savedUUID: String?) -> VolumeDecision {
        // A deliberate choice disambiguates cloned UUIDs for this mount only.
        if let currentSelection, let live = volumes.first(where: { $0.isSameMount(as: currentSelection) }) {
            return .selected(live)
        }
        if let savedUUID, !savedUUID.isEmpty {
            let matches = volumes.filter { $0.uuid?.lowercased() == savedUUID.lowercased() }
            if matches.isEmpty { return .savedNotFound }
            return matches.count == 1 ? .selected(matches[0]) : .ambiguous(matches)
        }
        return volumes.isEmpty ? .noVolumes : .choose(volumes)
    }
}

enum BatchPathPolicy {
    // POSIX separators are bytes, even when a combining mark follows the slash.
    private static func components(_ path: String) -> [String] {
        var parts: [String] = []
        for bytes in path.utf8.split(separator: 0x2F) {
            let part = String(decoding: bytes, as: UTF8.self)
            if part == ".." { _ = parts.popLast() }
            else if part != "." { parts.append(part) }
        }
        return parts
    }

    static func validateSource(path: String, device: UInt64, target: VolumeDescriptor,
                               relativePath: String) throws {
        let source = components(path)
        let mount = components(target.mountPath)
        guard device != target.device, !mount.starts(with: source), !source.starts(with: mount) else {
            throw TransferProblem("「\(relativePath)」位于中转 U 盘上或包含目标盘，请从盘外选择文件。")
        }
    }

    static func validateItem(mode: mode_t, relativePath: String) throws {
        switch mode & S_IFMT {
        case S_IFREG, S_IFDIR: return
        case S_IFLNK: throw TransferProblem("不支持符号链接「\(relativePath)」。")
        default: throw TransferProblem("不支持特殊文件「\(relativePath)」，只能传输普通文件和文件夹。")
        }
    }

    static func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.utf8.contains(0x2F), !name.utf8.contains(0) else {
            throw TransferProblem("无效文件名「\(name)」。")
        }
    }

    static func checkSibling(_ name: String, parent: String, existingLowercased: inout Set<String>) throws {
        guard existingLowercased.insert(name.lowercased()).inserted else {
            throw TransferProblem("「\(parent)/\(name)」与同一文件夹中的其他项目重名，目标盘可能不区分大小写。请先改名。")
        }
    }

    static func allocateName(for originalName: String, existingLowercased: inout Set<String>) -> String {
        if existingLowercased.insert(originalName.lowercased()).inserted { return originalName }
        var stem = originalName, suffix = ""
        if let dot = originalName.lastIndex(of: "."), dot != originalName.startIndex,
           originalName.index(after: dot) != originalName.endIndex {
            stem = String(originalName[..<dot])
            suffix = String(originalName[dot...])
        }
        var index = 2
        while true {
            let candidate = "\(stem) (\(index))\(suffix)"
            if existingLowercased.insert(candidate.lowercased()).inserted { return candidate }
            index += 1
        }
    }

    static let metadataReserve: Int64 = 1 << 20

    static func checkCapacity(requiredBytes: Int64, availableBytes: Int64?) -> Result<Void, TransferProblem> {
        guard requiredBytes >= 0, requiredBytes <= Int64.max - metadataReserve else {
            return .failure(TransferProblem("批次总大小异常，请分批传输。"))
        }
        if let availableBytes, availableBytes < requiredBytes + metadataReserve {
            return .failure(TransferProblem("中转 U 盘空间不足。需要 \(requiredBytes) 字节及 1 MiB 预留空间，可用 \(availableBytes) 字节。"))
        }
        return .success(())
    }

    static func validateSize(_ size: Int64, isFAT32: Bool, relativePath: String) throws {
        guard size >= 0 else { throw TransferProblem("「\(relativePath)」的文件大小异常。") }
        if isFAT32 && size > Int64(UInt32.max) {
            throw TransferProblem("「\(relativePath)」超过 FAT32 单文件大小上限，请改用 exFAT 盘或拆分文件。")
        }
    }

    static func stagingName(id: UUID) -> String { ".NanoKVM-\(id.uuidString).partial" }

    static func batchName(id: UUID, date: Date, timeZone: TimeZone = .gmt) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return "NanoKVM-\(formatter.string(from: date))-\(id.uuidString.prefix(8))"
    }
}
