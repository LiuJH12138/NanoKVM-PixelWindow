import AppKit
import Darwin
import DiskArbitration
import IOKit

struct USBVolume {
    let root: URL
    let name: String
    let uuid: String?
    let device: dev_t
    let availableBytes: Int64?
    let totalBytes: Int64?
    let isFAT32: Bool
    private let mediaID: UInt64?
    var hasMediaIdentity: Bool { mediaID != nil }

    init(root: URL, name: String, uuid: String?, device: dev_t, availableBytes: Int64? = nil,
         totalBytes: Int64? = nil, isFAT32: Bool = false, mediaID: UInt64? = nil) {
        self.root = root
        self.name = name
        self.uuid = uuid?.isEmpty == true ? nil : uuid
        self.device = device
        self.availableBytes = availableBytes
        self.totalBytes = totalBytes
        self.isFAT32 = isFAT32
        self.mediaID = mediaID
    }

    var descriptor: VolumeDescriptor { descriptor(at: root.path) }

    fileprivate func descriptor(at path: String) -> VolumeDescriptor {
        VolumeDescriptor(mountPath: path, name: name, uuid: uuid, device: UInt64(truncatingIfNeeded: device),
                         availableBytes: availableBytes, totalBytes: totalBytes)
    }

    func isSameMount(as other: USBVolume) -> Bool {
        guard let mediaID, let otherMediaID = other.mediaID else { return false }
        return mediaID == otherMediaID && descriptor.isSameMount(as: other.descriptor)
    }

    private static func mediaIdentifier(_ disk: DADisk) -> UInt64? {
        let media = DADiskCopyIOMedia(disk)
        guard media != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(media) }
        var value: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(media, &value) == KERN_SUCCESS else { return nil }
        return value
    }

    static func mounted() -> [USBVolume] {
        let keys: Set<URLResourceKey> = [.volumeIsReadOnlyKey, .volumeIsLocalKey, .volumeUUIDStringKey,
                                         .volumeLocalizedNameKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey]
        guard let session = DASessionCreate(nil),
              let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys),
                                                               options: [.skipHiddenVolumes]) else { return [] }
        return urls.compactMap { url -> USBVolume? in
            var st = stat()
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.volumeIsLocal == true, values.volumeIsReadOnly == false,
                  let disk = DADiskCreateFromVolumePath(nil, session, url as CFURL),
                  let info = DADiskCopyDescription(disk) as? [String: Any],
                  info[kDADiskDescriptionDeviceProtocolKey as String] as? String == "USB",
                  info[kDADiskDescriptionDeviceInternalKey as String] as? Bool != true,
                  let mount = info[kDADiskDescriptionVolumePathKey as String] as? URL,
                  mount.standardizedFileURL.path == url.standardizedFileURL.path,
                  lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return nil }
            let kind = info[kDADiskDescriptionVolumeKindKey as String] as? String
            return USBVolume(root: url, name: values.volumeLocalizedName ?? url.lastPathComponent,
                             uuid: values.volumeUUIDString, device: st.st_dev,
                             availableBytes: values.volumeAvailableCapacity.map(Int64.init),
                             totalBytes: values.volumeTotalCapacity.map(Int64.init),
                             isFAT32: ["msdos", "msdosfs", "fat32"].contains(kind?.lowercased() ?? ""),
                             mediaID: mediaIdentifier(disk))
        }.sorted { $0.root.path < $1.root.path }
    }

    // Disk Arbitration is needed at the important boundaries, not for each block of a large file.
    func validateMedia() throws {
        guard let mediaID else { return }
        guard let session = DASessionCreate(nil),
              let disk = DADiskCreateFromVolumePath(nil, session, root as CFURL),
              Self.mediaIdentifier(disk) == mediaID else { throw TransferProblem.disconnected }
    }
}

// Keep the unmount latch alive until the post-confirmation scan returns. A remount
// can reuse a path, device number and even the original media identifier.
struct USBVolumeCandidates {
    let disks: [USBVolume]
    private(set) var invalidated = false

    mutating func didUnmount(at url: URL?) {
        if url == nil || disks.contains(where: { $0.root.path == url?.path }) { invalidated = true }
    }

    func confirmed(at index: Int, in mounted: [USBVolume]) -> USBVolume? {
        guard !invalidated, disks.indices.contains(index) else { return nil }
        return mounted.first { $0.isSameMount(as: disks[index]) }
    }
}

enum BatchSource {
    case file(URL)
    case clipboard(filename: String, data: Data)
}

final class TransferCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var unmounted = false
    private var publishing = false

    var isCancelled: Bool { lock.withLock { cancelled } }
    var canCancel: Bool { lock.withLock { !publishing && !cancelled } }

    @discardableResult
    func cancel() -> Bool {
        lock.withLock {
            guard !publishing else { return false }
            cancelled = true
            return true
        }
    }

    func markUnmounted() { lock.withLock { unmounted = true } }

    fileprivate func checkMount() throws {
        try lock.withLock {
            if unmounted { throw TransferProblem.disconnected }
        }
    }

    fileprivate func check() throws {
        try lock.withLock {
            if unmounted { throw TransferProblem.disconnected }
            if cancelled { throw TransferProblem.cancelled }
        }
    }

    // Serialize the last possible cancellation with the decision to publish.
    fileprivate func beginPublication() throws {
        try lock.withLock {
            if unmounted { throw TransferProblem.disconnected }
            if cancelled { throw TransferProblem.cancelled }
            publishing = true
        }
    }
}

struct TransferProgress {
    enum Phase { case preparing, copying, publishing, ejecting }
    var phase: Phase = .preparing
    var completedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var completedFiles = 0
    var totalFiles = 0
    var currentFile = ""

    var percent: Double {
        if totalBytes > 0 { return Double(completedBytes) / Double(totalBytes) * 100 }
        if totalFiles > 0 { return Double(completedFiles) / Double(totalFiles) * 100 }
        return phase == .publishing || phase == .ejecting ? 100 : 0
    }
}

private func ioProblem(_ action: String, _ path: String, code: Int32 = errno) -> TransferProblem {
    TransferProblem("\(action)「\(path)」失败，\(String(cString: strerror(code)))。")
}

private struct FileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t

    init(_ st: stat) {
        device = st.st_dev
        inode = st.st_ino
    }

    func checkDirectory(_ path: String) throws {
        var st = stat()
        guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
              self == FileIdentity(st) else { throw TransferProblem.disconnected }
    }
}

private struct SourceFile {
    let url: URL
    let identity: FileIdentity
    let size: Int64
    let modified: timespec

    func verify(_ descriptor: Int32, path: String) throws {
        var st = stat()
        guard fstat(descriptor, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
              FileIdentity(st) == identity, st.st_size == size,
              st.st_mtimespec.tv_sec == modified.tv_sec, st.st_mtimespec.tv_nsec == modified.tv_nsec else {
            throw TransferProblem("源文件「\(path)」已变化，请重新传输。")
        }
    }
}

private struct BatchPlan {
    enum Contents { case directory, file(SourceFile), clipboard(Data) }
    struct Entry {
        let path: String
        let contents: Contents
    }
    var entries: [Entry] = []
    var progress = TransferProgress()
    let target: VolumeDescriptor
    let isFAT32: Bool

    init(volume: USBVolume) throws {
        target = volume.descriptor(at: try Self.physicalDirectory(volume.root).path)
        isFAT32 = volume.isFAT32
    }

    // Foundation can turn /private/var back into /var, a symlink rejected by O_NOFOLLOW_ANY.
    private static func physicalDirectory(_ directory: URL) throws -> URL {
        guard let path = realpath(directory.path, nil) else { throw ioProblem("定位目录", directory.lastPathComponent) }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    mutating func prepare(_ sources: [BatchSource], check: () throws -> Void,
                          report: (TransferProgress) -> Void) throws {
        guard !sources.isEmpty else { throw TransferProblem("请从 Finder 拖入文件或文件夹。") }
        var names = Set<String>()
        for source in sources {
            try check()
            switch source {
            case .file(let url):
                guard url.isFileURL else { throw TransferProblem("请选择本地文件或文件夹。") }
                try BatchPathPolicy.validateName(url.lastPathComponent)
                let name = BatchPathPolicy.allocateName(for: url.lastPathComponent, existingLowercased: &names)
                // Resolve only the enclosing path (not the selected entry, even for a dangling link).
                let original = try Self.physicalDirectory(url.deletingLastPathComponent())
                    .appendingPathComponent(url.lastPathComponent, isDirectory: false)
                try visit(original, path: name, check: check, report: report)
            case .clipboard(let filename, let data):
                try BatchPathPolicy.validateName(filename)
                let name = BatchPathPolicy.allocateName(for: filename, existingLowercased: &names)
                try add(.clipboard(data), path: name, size: Int64(data.count))
                report(progress)
            }
        }
    }

    private mutating func visit(_ url: URL, path: String,
                                check: () throws -> Void, report: (TransferProgress) -> Void) throws {
        try check()
        var st = stat()
        guard lstat(url.path, &st) == 0 else { throw ioProblem("读取", path) }
        try BatchPathPolicy.validateItem(mode: st.st_mode, relativePath: path)
        try BatchPathPolicy.validateSource(path: url.path, device: UInt64(truncatingIfNeeded: st.st_dev),
                                           target: target, relativePath: path)
        if st.st_mode & S_IFMT == S_IFREG {
            let file = SourceFile(url: url, identity: FileIdentity(st), size: st.st_size, modified: st.st_mtimespec)
            try add(.file(file), path: path, size: st.st_size)
            report(progress)
            return
        }
        entries.append(Entry(path: path, contents: .directory))
        progress.currentFile = path
        report(progress)
        var names = Set<String>()
        for child in try Self.children(of: url, path: path, check: check) {
            try BatchPathPolicy.checkSibling(child, parent: path, existingLowercased: &names)
            try visit(url.appendingPathComponent(child, isDirectory: false), path: "\(path)/\(child)",
                      check: check, report: report)
        }
    }

    // O_NOFOLLOW_ANY also closes the race where a previously inspected ancestor becomes a link.
    private static func children(of url: URL, path: String, check: () throws -> Void) throws -> [String] {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw ioProblem("打开文件夹", path) }
        guard let directory = fdopendir(fd) else {
            let error = ioProblem("读取文件夹", path)
            close(fd)
            throw error
        }
        defer { closedir(directory) }
        var children: [String] = []
        while true {
            try check()
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw ioProblem("读取文件夹", path) }
                break
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(bytes: bytes.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
            }
            guard let name else { throw TransferProblem("「\(path)」含有无法识别的文件名。") }
            if name != "." && name != ".." { children.append(name) }
        }
        return children.sorted()
    }

    private mutating func add(_ contents: Contents, path: String, size: Int64) throws {
        try BatchPathPolicy.validateSize(size, isFAT32: isFAT32, relativePath: path)
        let (total, overflow) = progress.totalBytes.addingReportingOverflow(size)
        guard !overflow else { throw TransferProblem("批次总大小异常，请分批传输。") }
        progress.totalBytes = total
        progress.totalFiles += 1
        progress.currentFile = path
        entries.append(Entry(path: path, contents: contents))
    }
}

// All destination operations are relative to pinned directory descriptors. A new volume
// appearing at the old path cannot inherit a write, rename or cleanup operation.
private final class BatchStage {
    let root: Int32
    let name: String
    private var fd: Int32 = -1
    private var created = false
    private var items: [(path: String, identity: FileIdentity, directory: Bool)] = []

    init(root: Int32, id: UUID) {
        self.root = root
        name = BatchPathPolicy.stagingName(id: id)
    }

    deinit { if fd >= 0 { close(fd) } }

    func create() throws {
        guard mkdirat(root, name, 0o700) == 0 else { throw ioProblem("创建暂存目录", name) }
        created = true
        fd = openat(root, name, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw ioProblem("打开暂存目录", name) }
    }

    func checkIdentity() throws {
        var current = stat(), original = stat()
        guard fstat(fd, &original) == 0, fstatat(root, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              FileIdentity(current) == FileIdentity(original) else {
            throw TransferProblem("暂存目录「\(name)」已变化，传输已中止。")
        }
    }

    private func withParent(of path: String, _ body: (Int32, String) throws -> Void) throws {
        let bytes = path.utf8
        guard let slash = bytes.lastIndex(of: 0x2F) else { return try body(fd, path) }
        let directory = String(decoding: bytes[..<slash], as: UTF8.self)
        let parent = openat(fd, directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw ioProblem("打开上级目录", path) }
        defer { close(parent) }
        try body(parent, String(decoding: bytes[bytes.index(after: slash)...], as: UTF8.self))
    }

    func makeDirectory(_ path: String) throws {
        try withParent(of: path) { parent, leaf in
            var st = stat()
            guard mkdirat(parent, leaf, 0o700) == 0,
                  fstatat(parent, leaf, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  st.st_mode & S_IFMT == S_IFDIR else { throw ioProblem("创建文件夹", path) }
            items.append((path, FileIdentity(st), true))
        }
    }

    func makeFile(_ path: String, writeContents: (Int32) throws -> Void) throws {
        try withParent(of: path) { parent, leaf in
            let file = openat(parent, leaf, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard file >= 0 else { throw ioProblem("创建文件", path) }
            do {
                var st = stat()
                guard fstat(file, &st) == 0 else { throw ioProblem("读取文件信息", path) }
                items.append((path, FileIdentity(st), false))
                try writeContents(file)
            } catch {
                close(file)
                throw error
            }
            guard close(file) == 0 else { throw ioProblem("关闭文件", path) }
        }
    }

    func publish(as batch: String) throws {
        guard renameatx_np(root, name, root, batch, UInt32(RENAME_EXCL)) == 0 else {
            throw ioProblem("发布批次", batch)
        }
        created = false
    }

    func cleanUp(validate: () throws -> Void) throws {
        guard created else { return }
        try validate()
        try checkIdentity()
        // Never recursively delete an unknown subtree. Unlink only entries we created.
        for item in items.reversed() {
            try validate()
            try withParent(of: item.path) { parent, leaf in
                var st = stat()
                guard fstatat(parent, leaf, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw ioProblem("检查暂存文件", item.path)
                }
                guard FileIdentity(st) == item.identity else {
                    throw TransferProblem("「\(item.path)」已被替换，未删除该项目。")
                }
                guard unlinkat(parent, leaf, item.directory ? AT_REMOVEDIR : 0) == 0 else {
                    throw ioProblem("清理", item.path)
                }
            }
        }
        try validate()
        try checkIdentity()
        guard unlinkat(root, name, AT_REMOVEDIR) == 0 else { throw ioProblem("清理暂存目录", name) }
        created = false
    }
}

struct USBBatch {
    private static let chunkSize = 1 << 20

    static func copy(_ urls: [URL], to root: URL, device: dev_t, validate: () throws -> Void,
                     cancellation: TransferCancellation = TransferCancellation(),
                     onProgress: (TransferProgress) -> Void = { _ in }) throws -> URL {
        try copy(urls.map(BatchSource.file), to: root, device: device, validate: validate,
                 cancellation: cancellation, onProgress: onProgress)
    }

    static func copy(_ sources: [BatchSource], to root: URL, device: dev_t, validate: () throws -> Void,
                     cancellation: TransferCancellation = TransferCancellation(),
                     onProgress: (TransferProgress) -> Void = { _ in }) throws -> URL {
        let volume = USBVolume(root: root, name: root.lastPathComponent, uuid: nil, device: device)
        return try publish(sources, to: volume, validate: validate, cancellation: cancellation,
                           onProgress: onProgress).url
    }

    static func transfer(_ urls: [URL], to volume: USBVolume, validate: () throws -> Void,
                         eject: (URL) throws -> Void, cancellation: TransferCancellation = TransferCancellation(),
                         onProgress: (TransferProgress) -> Void = { _ in }) throws -> String {
        try transfer(urls.map(BatchSource.file), to: volume, validate: validate, eject: eject,
                     cancellation: cancellation, onProgress: onProgress)
    }

    static func transfer(_ sources: [BatchSource], to volume: USBVolume, validate: () throws -> Void,
                         eject: (URL) throws -> Void, cancellation: TransferCancellation = TransferCancellation(),
                         onProgress: (TransferProgress) -> Void = { _ in }) throws -> String {
        // publish() closes every open descriptor before the device is ejected.
        let batch = try publish(sources, to: volume, validate: validate,
                                cancellation: cancellation, onProgress: onProgress)
        var progress = batch.progress
        progress.phase = .ejecting
        onProgress(progress)
        do {
            try validate()
            try volume.validateMedia()
            try batch.mount.checkDirectory(volume.root.path)
            try cancellation.checkMount()
            try eject(volume.root)
        } catch {
            throw TransferProblem("文件已复制到「\(batch.url.lastPathComponent)」但推出失败，请在 Finder 推出后再拨到 T。\n\(error.localizedDescription)")
        }
        return batch.url.lastPathComponent
    }

    private static func publish(_ sources: [BatchSource], to volume: USBVolume, validate: () throws -> Void,
                                cancellation: TransferCancellation, onProgress: (TransferProgress) -> Void)
        throws -> (url: URL, progress: TransferProgress, mount: FileIdentity) {
        try cancellation.check()
        let root = open(volume.root.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw TransferProblem.disconnected }
        defer { close(root) }
        var st = stat()
        guard fstat(root, &st) == 0, volume.device == -1 || volume.device == st.st_dev else {
            throw TransferProblem.disconnected
        }
        let mount = FileIdentity(st)
        func validateMount() throws {
            try cancellation.checkMount()
            try validate()
            try mount.checkDirectory(volume.root.path)
            try cancellation.checkMount()
        }
        func check() throws {
            try validateMount()
            try cancellation.check()
        }

        try check()
        try volume.validateMedia()
        var plan = try BatchPlan(volume: volume)
        onProgress(plan.progress)
        try plan.prepare(sources, check: cancellation.check, report: onProgress)
        try check()
        var space = statfs()
        guard fstatfs(root, &space) == 0 else { throw ioProblem("检查可用空间", volume.name) }
        let (free, overflow) = space.f_bavail.multipliedReportingOverflow(by: UInt64(space.f_bsize))
        let actual = overflow ? Int64.max : Int64(clamping: free)
        try BatchPathPolicy.checkCapacity(requiredBytes: plan.progress.totalBytes,
                                          availableBytes: min(volume.availableBytes ?? actual, actual)).get()

        let id = UUID()
        let stage = BatchStage(root: root, id: id)
        var progress = plan.progress
        progress.phase = .copying
        progress.currentFile = ""
        onProgress(progress)
        do {
            try volume.validateMedia()
            try check()
            try stage.create()
            var buffer = [UInt8](repeating: 0, count: chunkSize)
            for entry in plan.entries {
                progress.currentFile = entry.path
                onProgress(progress)
                try check()
                try stage.checkIdentity()
                if case .directory = entry.contents {
                    try stage.makeDirectory(entry.path)
                    continue
                }
                try stage.makeFile(entry.path) { destination in
                    try stream(entry, to: destination, buffer: &buffer, check: check) { count in
                        progress.completedBytes += Int64(count)
                        onProgress(progress)
                    }
                    try check()
                }
                progress.completedFiles += 1
                onProgress(progress)
            }
            let name = BatchPathPolicy.batchName(id: id, date: Date(), timeZone: .current)
            progress.phase = .publishing
            progress.currentFile = ""
            onProgress(progress)
            try volume.validateMedia()
            try check()
            try stage.checkIdentity()
            try cancellation.beginPublication()
            try stage.publish(as: name)
            return (volume.root.appendingPathComponent(name, isDirectory: true), progress, mount)
        } catch {
            let cause = error
            do {
                try stage.cleanUp(validate: validateMount)
            } catch {
                let detail = error.localizedDescription == cause.localizedDescription ? "" : "\n\(error.localizedDescription)"
                throw TransferProblem("\(cause.localizedDescription)\(detail)\n暂存目录清理未完成：\(stage.name)")
            }
            throw cause
        }
    }

    private static func stream(_ entry: BatchPlan.Entry, to destination: Int32, buffer: inout [UInt8],
                               check: () throws -> Void, advanced: (Int) -> Void) throws {
        func writeChunk(_ bytes: UnsafeRawBufferPointer) throws {
            var offset = 0
            while offset < bytes.count {
                try check()
                let count = write(destination, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw ioProblem("写入", entry.path) }
                offset += count
                advanced(count)
            }
        }

        switch entry.contents {
        case .clipboard(let data):
            try data.withUnsafeBytes { bytes in
                for start in stride(from: 0, to: bytes.count, by: chunkSize) {
                    let end = min(start + chunkSize, bytes.count)
                    try writeChunk(UnsafeRawBufferPointer(rebasing: bytes[start..<end]))
                }
            }
        case .file(let file):
            let source = open(file.url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard source >= 0 else { throw ioProblem("打开源文件", entry.path) }
            defer { close(source) }
            try file.verify(source, path: entry.path)
            var remaining = file.size
            while remaining > 0 {
                try check()
                let length = Int(min(remaining, Int64(chunkSize)))
                let count = buffer.withUnsafeMutableBytes { read(source, $0.baseAddress, length) }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw ioProblem("读取源文件", entry.path, code: count == 0 ? EIO : errno) }
                try buffer.withUnsafeBytes { try writeChunk(UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
                remaining -= Int64(count)
            }
            try file.verify(source, path: entry.path)
        case .directory: break
        }
    }
}

@MainActor
private final class TransferPanel: NSPanel {
    private let phaseLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")
    private let counts = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let cancelButton = NSButton(title: "取消", target: nil, action: nil)
    private let cancellation: TransferCancellation
    private var ejecting = false

    init(volume: USBVolume, cancellation: TransferCancellation) {
        self.cancellation = cancellation
        super.init(contentRect: NSRect(x: 0, y: 0, width: 500, height: 165), styleMask: [.titled],
                   backing: .buffered, defer: false)
        title = "复制到「\(volume.name)」"
        setAccessibilityIdentifier("kvm.transferProgress")
        phaseLabel.frame = NSRect(x: 20, y: 124, width: 460, height: 22)
        phaseLabel.font = .boldSystemFont(ofSize: 14)
        pathLabel.frame = NSRect(x: 20, y: 97, width: 460, height: 20)
        pathLabel.lineBreakMode = .byTruncatingMiddle
        bar.frame = NSRect(x: 20, y: 73, width: 460, height: 14)
        bar.style = .bar
        bar.minValue = 0
        bar.maxValue = 100
        counts.frame = NSRect(x: 20, y: 49, width: 460, height: 20)
        counts.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        cancelButton.frame = NSRect(x: 390, y: 10, width: 98, height: 32)
        cancelButton.target = self
        cancelButton.action = #selector(cancelTransfer)
        for view in [phaseLabel, pathLabel, bar, counts, cancelButton] as [NSView] {
            contentView?.addSubview(view)
        }
        showProgress(TransferProgress())
    }

    @objc func cancelTransfer() {
        showCancellation(accepted: cancellation.cancel())
    }

    func showCancellation(accepted: Bool) {
        cancelButton.isEnabled = false
        if accepted { phaseLabel.stringValue = "正在取消并清理暂存目录…" }
        else if ejecting { phaseLabel.stringValue = "文件已发布，正在安全推出，无法取消。请保持拨键在 H。" }
        else { phaseLabel.stringValue = "批次已进入发布阶段，无法取消。请保持拨键在 H，等待安全推出。" }
    }

    func showProgress(_ value: TransferProgress) {
        guard !cancellation.isCancelled else { return }
        pathLabel.stringValue = value.currentFile
        switch value.phase {
        case .preparing:
            phaseLabel.stringValue = "正在准备… 请保持拨键在 H"
            bar.isIndeterminate = true
            bar.startAnimation(nil)
            counts.stringValue = "已检查 \(value.totalFiles) 个文件，共 \(value.totalBytes) 字节"
            return
        case .copying: phaseLabel.stringValue = "正在复制… 请保持拨键在 H"
        case .publishing:
            if cancellation.canCancel { phaseLabel.stringValue = "正在发布批次…" }
            else { showCancellation(accepted: false) }
        case .ejecting:
            ejecting = true
            showCancellation(accepted: false)
        }
        if bar.isIndeterminate {
            bar.stopAnimation(nil)
            bar.isIndeterminate = false
        }
        bar.doubleValue = value.percent
        counts.stringValue = "\(Int(value.percent))%  ·  \(value.completedBytes) / \(value.totalBytes) 字节  ·  \(value.completedFiles) / \(value.totalFiles) 个文件"
        cancelButton.isEnabled = cancellation.canCancel
    }
}

// Each caller can withdraw its own request. Remove callbacks before invoking any
// of them so a late timeout or a reentrant close cannot resolve a request twice.
@MainActor
final class TransferCloseRequests {
    private var callbacks: [UUID: (Bool) -> Void] = [:]
    var isEmpty: Bool { callbacks.isEmpty }

    func add(timeout: TimeInterval?, onDecision: @escaping (Bool) -> Void,
             onLastWithdrawal: @escaping () -> Void) -> @MainActor () -> Void {
        let id = UUID()
        let withdraw: @MainActor () -> Void = { [weak self] in
            guard let self, let callback = self.callbacks.removeValue(forKey: id) else { return }
            if self.callbacks.isEmpty { onLastWithdrawal() }
            callback(false)
        }
        if let timeout, timeout.isFinite {
            let deadline = DispatchWorkItem { withdraw() }
            callbacks[id] = { allow in deadline.cancel(); onDecision(allow) }
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, timeout), execute: deadline)
        } else {
            callbacks[id] = onDecision
        }
        return withdraw
    }

    func resolve(_ allow: Bool) {
        let pending = callbacks.values
        callbacks.removeAll()
        for callback in pending { callback(allow) }
    }
}

@MainActor
final class USBTransfer {
    let window: NSWindow
    private let worker = DispatchQueue(label: "kvm.usb.transfer", qos: .userInitiated)
    private var selection: VolumeSelection
    private var selectedMount: USBVolume?
    private var target: USBVolume?
    private var cancellation: TransferCancellation?
    private var progressPanel: TransferPanel?
    private var chooser: NSAlert?
    private var candidates: USBVolumeCandidates?
    private var interruption: NSAlert?
    private let closeRequests = TransferCloseRequests()
    private var closeWhenFinished = false
    private var unmountObserver: NSObjectProtocol?
    private var mountObserver: NSObjectProtocol?
    private let notifications = NSWorkspace.shared.notificationCenter
    private(set) var cachedAutomationStatus = AutomationUSBStatus(
        mounted: false, busy: false, savedUUID: nil, selectedVolume: nil, volumes: []
    )
    var canStartTransfer: () -> Bool = { true }
    var busy: Bool { cancellation != nil || !closeRequests.isEmpty }
    var canDrop: Bool { !busy && window.attachedSheet == nil && canStartTransfer() }

    init(window: NSWindow) {
        self.window = window
        let diskKey = "TransferVolumeUUID"
        selection = VolumeSelection(savedUUID: UserDefaults.standard.string(forKey: diskKey)) { uuid in
            if let uuid { UserDefaults.standard.set(uuid, forKey: diskKey) }
            else { UserDefaults.standard.removeObject(forKey: diskKey) }
        }
        mountObserver = notifications.addObserver(forName: NSWorkspace.didMountNotification,
                                                  object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshCachedAutomationStatus() }
        }
        unmountObserver = notifications.addObserver(forName: NSWorkspace.didUnmountNotification,
                                                    object: nil, queue: .main) { [weak self] event in
            let url = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            MainActor.assumeIsolated {
                guard let self else { return }
                self.candidates?.didUnmount(at: url)
                if self.candidates?.invalidated == true, let chooser = self.chooser {
                    (chooser.accessoryView as? NSPopUpButton)?.isEnabled = false
                    chooser.buttons.first?.title = "刷新列表"
                    chooser.informativeText = "挂载状态已变化，请刷新列表后重新选择。"
                }
                if url == nil || self.selectedMount?.root.path == url?.path { self.selectedMount = nil }
                if let target = self.target, url == nil || target.root.path == url?.path {
                    self.cancellation?.markUnmounted()
                }
                self.refreshCachedAutomationStatus()
            }
        }
        refreshCachedAutomationStatus()
    }

    deinit {
        if let mountObserver { notifications.removeObserver(mountObserver) }
        if let unmountObserver { notifications.removeObserver(unmountObserver) }
    }

    func offerClipboard(_ text: String?) {
        guard canDrop else { return }
        guard let text, !text.isEmpty else {
            alert("剪贴板没有文本", "请先在 Mac 上复制要传送的文字。")
            return
        }
        let panel = NSAlert()
        panel.messageText = "通过中转 U 盘传送剪贴板文本？"
        panel.informativeText = "文字将直接写入中转 U 盘的「剪贴板.txt」，默认保留原文和换行。安全推出后再拨到 T。"
        let compatible = NSButton(checkboxWithTitle: "兼容旧版 Windows 记事本（CRLF 换行与 UTF-8 BOM）",
                                  target: nil, action: nil)
        compatible.state = .off
        compatible.sizeToFit()
        panel.accessoryView = compatible
        panel.addButton(withTitle: "传到中转 U 盘")
        panel.addButton(withTitle: "取消")
        panel.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let mode: ClipboardLineEndingMode = compatible.state == .on ? .legacyWindowsCRLFWithBOM : .exactUTF8
            // The confirmation sheet is still attached within AppKit's completion handler.
            DispatchQueue.main.async {
                self.sendClipboardText(text, mode: mode)
            }
        }
    }

    func sendClipboardText(_ text: String, mode: ClipboardLineEndingMode) {
        guard canDrop, !text.isEmpty else { return }
        enumerate { [.clipboard(filename: "剪贴板.txt", data: ClipboardPayload.encode(text, mode: mode))] }
    }

    @discardableResult
    func accept(_ urls: [URL]) -> Bool {
        guard canDrop, !urls.isEmpty else { return false }
        enumerate { urls.map(BatchSource.file) }
        return true
    }

    func chooseDrive() {
        guard canDrop else { return }
        enumerate { [] }
    }

    private func enumerate(_ makeSources: @escaping () -> [BatchSource]) {
        guard canDrop else { return }
        let token = TransferCancellation()
        cancellation = token
        worker.async {
            let disks = USBVolume.mounted()
            let sources = token.isCancelled ? [] : makeSources()
            DispatchQueue.main.async {
                self.resolve(disks, sources: sources, token: token)
            }
        }
    }

    private func resolve(_ disks: [USBVolume], sources: [BatchSource], token: TransferCancellation) {
        let descriptors = disks.map(\.descriptor)
        let savedUUID = selection.savedUUID
        // A cancelled scan or a manual choice still provides evidence of duplicate IDs.
        selection.observe(descriptors)
        guard cancellation === token else { return }
        if let selectedMount, !disks.contains(where: { $0.isSameMount(as: selectedMount) }) {
            self.selectedMount = nil
        }
        let decision = VolumeSelection.selectVolume(from: descriptors,
            currentSelection: sources.isEmpty ? nil : selectedMount?.descriptor,
            savedUUID: sources.isEmpty ? nil : savedUUID)
        switch decision {
        case .selected(let selected):
            guard let volume = disks.first(where: { $0.descriptor.isSameMount(as: selected) }) else {
                finish(.failure(TransferProblem.disconnected))
                return
            }
            start(sources, volume: volume, token: token)
        case .savedNotFound:
            finish()
            alert("找不到已选的中转 U 盘", "请接回原盘，拨到 H 后再试。要换盘，请使用「控制 → 选择中转 U 盘」。")
        case .noVolumes:
            finish()
            alert("没有可写的 USB 存储盘", "请将中转 U 盘拨到 H，等 Finder 显示 U 盘后再试。")
        case .choose:
            choose(disks, sources: sources, token: token)
        case .ambiguous(let matches):
            choose(disks.filter { matches.contains($0.descriptor) }, sources: sources, token: token,
                   title: "多个 U 盘具有相同 UUID，请手动选择")
        }
    }

    private func choose(_ disks: [USBVolume], sources: [BatchSource], token: TransferCancellation,
                        title: String = "选择 NanoKVM 上的中转 U 盘") {
        let panel = NSAlert()
        chooser = panel
        candidates = USBVolumeCandidates(disks: disks)
        panel.messageText = title
        panel.informativeText = "请核对卷名、路径和容量。每批完成后会推出整个 USB 设备。"
        let list = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 520, height: 28))
        for disk in disks {
            let prefix = selection.isDuplicate(disk.uuid) ? "【重复标识】" : ""
            list.addItem(withTitle: prefix + disk.descriptor.displayTitle)
        }
        if disks.contains(where: { selection.isDuplicate($0.uuid) }) {
            panel.informativeText += "\n标有「重复标识」的盘仅本次挂载有效，重新接入后需再次确认。"
        }
        panel.accessoryView = list
        panel.addButton(withTitle: sources.isEmpty ? "选择" : "复制到此盘")
        panel.addButton(withTitle: "取消")
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            guard let self, let panel, self.chooser === panel, self.cancellation === token else { return }
            self.chooser = nil
            let index = list.indexOfSelectedItem
            guard response == .alertFirstButtonReturn, disks.indices.contains(index) else {
                self.finish()
                return
            }
            let warned = self.selection.isDuplicate(disks[index].uuid)
            self.worker.async {
                let mounted = USBVolume.mounted()
                DispatchQueue.main.async {
                    self.confirmChoice(at: index, in: mounted, warned: warned, sources: sources, token: token)
                }
            }
        }
    }

    private func confirmChoice(at index: Int, in mounted: [USBVolume], warned: Bool,
                               sources: [BatchSource], token: TransferCancellation) {
        selection.observe(mounted.map(\.descriptor))
        guard cancellation === token, let candidates else { return }
        self.candidates = nil
        guard candidates.disks.indices.contains(index), candidates.disks[index].hasMediaIdentity else {
            finish()
            alert("无法验证 U 盘介质身份", "未能读取该 U 盘的硬件介质标识，为防止换盘误写已停止传输。请重新拔插后再试。")
            return
        }
        guard let volume = candidates.confirmed(at: index, in: mounted),
              warned || !selection.isDuplicate(volume.uuid) else {
            if mounted.isEmpty {
                finish()
                alert("原盘已断开", "未开始传输。请接回原盘后重新选择中转 U 盘。")
            } else {
                choose(mounted, sources: sources, token: token, title: "挂载状态或标识已变化，请重新选择中转 U 盘")
            }
            return
        }
        selectedMount = volume
        selection.remember(volume.descriptor)
        if sources.isEmpty { finish() }
        else { start(sources, volume: volume, token: token) }
    }

    private func start(_ sources: [BatchSource], volume: USBVolume, token: TransferCancellation) {
        guard volume.hasMediaIdentity else {
            finish()
            alert("无法验证 U 盘介质身份", "未能读取该 U 盘的硬件介质标识，为防止换盘误写已停止传输。请重新拔插后再试。")
            return
        }
        target = volume
        let progress = TransferPanel(volume: volume, cancellation: token)
        progressPanel = progress
        window.beginSheet(progress)
        worker.async {
            var lastUpdate = 0.0
            var previous: TransferProgress.Phase?
            let result = Result {
                try USBBatch.transfer(sources, to: volume, validate: token.checkMount,
                    eject: { try NSWorkspace.shared.unmountAndEjectDevice(at: $0) },
                    cancellation: token, onProgress: { value in
                        // Throttle only the UI. I/O still checks each block and reports exact counts.
                        let now = ProcessInfo.processInfo.systemUptime
                        guard value.phase != previous || now - lastUpdate >= 0.05 else { return }
                        lastUpdate = now
                        previous = value.phase
                        DispatchQueue.main.async { progress.showProgress(value) }
                    })
            }
            DispatchQueue.main.async { self.finish(result) }
        }
    }

    /// A timeout or the returned withdrawal closure declines only this caller's
    /// request. Neither can authorize an exit while publication is in progress.
    @discardableResult
    func confirmInterruptionForClose(timeout: TimeInterval? = nil,
                                     onDecision: @escaping (Bool) -> Void) -> @MainActor () -> Void {
        guard busy else { onDecision(true); return {} }
        window.makeKeyAndOrderFront(nil)
        window.attachedSheet?.makeKeyAndOrderFront(nil)
        let withdraw = closeRequests.add(timeout: timeout, onDecision: onDecision) { [weak self] in
            self?.closeWhenFinished = false
            self?.dismissInterruption()
        }
        guard let token = cancellation, interruption == nil, !closeWhenFinished else { return withdraw }
        let panel = NSAlert()
        interruption = panel
        panel.alertStyle = .critical // Present over the active progress or selection sheet.
        let cancellable = token.canCancel
        panel.messageText = cancellable ? "传输正在进行，要取消并退出吗？" : "正在完成传输，请保持拨键在 H"
        panel.informativeText = cancellable ? "取消后将先清理本批暂存文件，再退出。" : "当前阶段不能再取消。请等待清理或安全推出完成。"
        panel.addButton(withTitle: "继续传输")
        panel.addButton(withTitle: cancellable ? "取消传输并退出" : "完成后退出")
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            guard let self, let panel, self.interruption === panel, self.cancellation === token else { return }
            self.interruption = nil
            guard response == .alertSecondButtonReturn else { self.resolveClose(false); return }
            self.closeWhenFinished = true
            // Only cancel() is serialized with beginPublication(). The button title
            // reflects an earlier snapshot and may already be out of date.
            let accepted = token.cancel()
            if let progress = self.progressPanel {
                progress.showCancellation(accepted: accepted)
            } else if accepted {
                if let chooser = self.chooser {
                    self.chooser = nil
                    self.window.endSheet(chooser.window, returnCode: .abort)
                }
                self.finish()
            }
        }
        return withdraw
    }

    private func resolveClose(_ allow: Bool) {
        closeWhenFinished = false
        closeRequests.resolve(allow)
    }

    private func dismissInterruption() {
        if let prompt = interruption {
            interruption = nil
            window.endSheet(prompt.window, returnCode: .abort)
        }
    }

    private func finish(_ result: Result<String, Error>? = nil) {
        candidates = nil
        dismissInterruption()
        if let progress = progressPanel {
            window.endSheet(progress)
            progress.orderOut(nil)
            progressPanel = nil
        }
        cancellation = nil
        target = nil
        let close = closeWhenFinished
        if !close { resolveClose(false) }
        switch result {
        case .success(let name):
            selectedMount = nil
            alert("U 盘已安全推出，现在可以拨到 T", "请在 Windows 的 U 盘中打开「\(name)」。下次传输前，请先在 Windows 安全弹出 U 盘，再拨回 H。") {
                if close { self.resolveClose(true) }
            }
        case .failure(let error) where (error as? TransferProblem) != .cancelled:
            alert("传送未完成", error.localizedDescription) {
                if close { self.resolveClose(true) }
            }
        default:
            if close { resolveClose(true) }
        }
    }

    private func alert(_ title: String, _ detail: String, completion: @escaping () -> Void = {}) {
        let panel = NSAlert()
        panel.messageText = title
        panel.informativeText = detail
        panel.addButton(withTitle: "好")
        panel.beginSheetModal(for: window) { _ in completion() }
    }

    // MARK: - Headless Local Automation (Zero-Modal, Zero-Focus)

    private func buildAutomationStatus(from disks: [USBVolume]) -> AutomationUSBStatus {
        let descriptors = disks.map(\.descriptor)
        selection.observe(descriptors)
        let decision = VolumeSelection.selectVolume(from: descriptors,
                                                    currentSelection: selectedMount?.descriptor,
                                                    savedUUID: selection.savedUUID)
        let activeDesc: VolumeDescriptor?
        switch decision {
        case .selected(let desc): activeDesc = desc
        case .choose(let list) where list.count == 1: activeDesc = list[0]
        default: activeDesc = nil
        }
        let volumes = disks.map { disk in
            AutomationUSBVolume(
                name: disk.name,
                mountPath: disk.root.path,
                uuid: disk.uuid,
                availableBytes: disk.availableBytes,
                totalBytes: disk.totalBytes,
                isFAT32: disk.isFAT32,
                selected: activeDesc.map { disk.descriptor.isSameMount(as: $0) } ?? false
            )
        }
        let status = AutomationUSBStatus(
            mounted: !volumes.isEmpty,
            busy: busy,
            savedUUID: selection.savedUUID,
            selectedVolume: activeDesc?.name,
            volumes: volumes
        )
        cachedAutomationStatus = status
        return status
    }

    func refreshCachedAutomationStatus() {
        worker.async {
            let disks = USBVolume.mounted()
            DispatchQueue.main.async { [weak self] in
                _ = self?.buildAutomationStatus(from: disks)
            }
        }
    }

    func automationStatus(completion: @escaping @MainActor (AutomationUSBStatus) -> Void) {
        worker.async {
            let disks = USBVolume.mounted()
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    completion(AutomationUSBStatus(mounted: false, busy: false, savedUUID: nil, selectedVolume: nil, volumes: []))
                    return
                }
                completion(self.buildAutomationStatus(from: disks))
            }
        }
    }

    private func resolveAutomationVolume(from disks: [USBVolume], filter: String?) -> Result<USBVolume, TransferProblem> {
        let descriptors = disks.map(\.descriptor)
        selection.observe(descriptors)
        if let filter, !filter.isEmpty {
            let matches = disks.filter {
                $0.root.path == filter ||
                $0.name.caseInsensitiveCompare(filter) == .orderedSame ||
                ($0.uuid?.caseInsensitiveCompare(filter) == .orderedSame)
            }
            guard !matches.isEmpty else {
                let available = disks.map { "\($0.name) (\($0.root.path))" }.joined(separator: "、")
                let hint = available.isEmpty ? "当前未检测到可写 USB 存储盘。" : "当前可用盘：\(available)。"
                return .failure(TransferProblem("未找到指定中转 U 盘「\(filter)」。\(hint)"))
            }
            guard matches.count == 1 else {
                return .failure(TransferProblem("匹配到多个名为「\(filter)」的 U 盘，请改用完整挂载路径 --volume /Volumes/... 指定。"))
            }
            return .success(matches[0])
        }
        let decision = VolumeSelection.selectVolume(from: descriptors,
                                                    currentSelection: selectedMount?.descriptor,
                                                    savedUUID: selection.savedUUID)
        switch decision {
        case .selected(let desc):
            guard let vol = disks.first(where: { $0.descriptor.isSameMount(as: desc) }) else {
                return .failure(.disconnected)
            }
            return .success(vol)
        case .choose(let list) where list.count == 1:
            guard let vol = disks.first(where: { $0.descriptor.isSameMount(as: list[0]) }) else {
                return .failure(.disconnected)
            }
            return .success(vol)
        case .choose(let list):
            let names = list.map { "\($0.name) (\($0.mountPath))" }.joined(separator: "、")
            return .failure(TransferProblem("检测到多个可写 USB 存储盘（\(names)），请通过 --volume 指定目标盘。"))
        case .ambiguous(let list):
            let names = list.map { "\($0.name) (\($0.mountPath))" }.joined(separator: "、")
            return .failure(TransferProblem("检测到重复 UUID 的多个 U 盘（\(names)），请通过 --volume 挂载路径指定。"))
        case .savedNotFound:
            return .failure(TransferProblem("找不到已绑定的中转 U 盘，请确认拨键已切至 H 并等待 macOS 挂载，或使用 --volume 指定。"))
        case .noVolumes:
            return .failure(TransferProblem("当前未检测到可写 USB 存储盘，请将中转 U 盘拨至 H 后重试。"))
        }
    }

    func automationSendText(_ text: String, filename: String = "剪贴板.txt",
                            legacyCRLF: Bool = false, eject: Bool = true, volumeFilter: String? = nil,
                            completion: @escaping @MainActor (Result<(batchName: String, volumeName: String, ejected: Bool), Error>) -> Void) {
        let mode: ClipboardLineEndingMode = legacyCRLF ? .legacyWindowsCRLFWithBOM : .exactUTF8
        let payload = ClipboardPayload.encode(text, mode: mode)
        automationTransfer(sources: [.clipboard(filename: filename, data: payload)],
                           eject: eject, volumeFilter: volumeFilter, completion: completion)
    }

    func automationSendFiles(_ paths: [String], eject: Bool = true, volumeFilter: String? = nil,
                             completion: @escaping @MainActor (Result<(batchName: String, volumeName: String, ejected: Bool), Error>) -> Void) {
        let urls = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        automationTransfer(sources: urls.map(BatchSource.file),
                           eject: eject, volumeFilter: volumeFilter, completion: completion)
    }

    private func automationTransfer(
        sources: [BatchSource], eject: Bool, volumeFilter: String?,
        completion: @escaping @MainActor (Result<(batchName: String, volumeName: String, ejected: Bool), Error>) -> Void
    ) {
        guard !busy && canStartTransfer() else {
            completion(.failure(TransferProblem("当前已有中转 U 盘传输任务正在运行，请稍后重试。")))
            return
        }
        let token = TransferCancellation()
        cancellation = token
        worker.async {
            let disks = USBVolume.mounted()
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    completion(.failure(TransferProblem("应用已退出。")))
                    return
                }
                guard self.cancellation === token else {
                    completion(.failure(TransferProblem.cancelled))
                    return
                }
                _ = self.buildAutomationStatus(from: disks)
                let volume: USBVolume
                switch self.resolveAutomationVolume(from: disks, filter: volumeFilter) {
                case .success(let v): volume = v
                case .failure(let err):
                    self.cancellation = nil
                    completion(.failure(err))
                    return
                }
                guard volume.hasMediaIdentity else {
                    self.cancellation = nil
                    completion(.failure(TransferProblem("无法验证 U 盘介质身份，已中止写入。")))
                    return
                }
                self.target = volume
                self.worker.async {
                    let result = Result<(batchName: String, volumeName: String, ejected: Bool), Error> {
                        if eject {
                            let batch = try USBBatch.transfer(
                                sources, to: volume, validate: token.checkMount,
                                eject: { try NSWorkspace.shared.unmountAndEjectDevice(at: $0) },
                                cancellation: token
                            )
                            return (batch, volume.name, true)
                        } else {
                            let url = try USBBatch.copy(
                                sources, to: volume.root, device: volume.device,
                                validate: token.checkMount, cancellation: token
                            )
                            return (url.lastPathComponent, volume.name, false)
                        }
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self else {
                            completion(result)
                            return
                        }
                        self.cancellation = nil
                        self.target = nil
                        if case .success(let info) = result {
                            self.selectedMount = info.ejected ? nil : volume
                            self.selection.remember(volume.descriptor)
                        }
                        self.refreshCachedAutomationStatus()
                        completion(result)
                    }
                }
            }
        }
    }

    func automationEject(volumeFilter: String? = nil,
                         completion: @escaping @MainActor (Result<String, Error>) -> Void) {
        guard !busy && canStartTransfer() else {
            completion(.failure(TransferProblem("当前已有中转 U 盘传输任务正在运行，暂无法推出。")))
            return
        }
        let token = TransferCancellation()
        cancellation = token
        worker.async {
            let disks = USBVolume.mounted()
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    completion(.failure(TransferProblem("应用已退出。")))
                    return
                }
                guard self.cancellation === token else {
                    completion(.failure(TransferProblem.cancelled))
                    return
                }
                let volume: USBVolume
                switch self.resolveAutomationVolume(from: disks, filter: volumeFilter) {
                case .success(let v): volume = v
                case .failure(let err):
                    self.cancellation = nil
                    completion(.failure(err))
                    return
                }
                self.worker.async {
                    let result = Result<String, Error> {
                        try volume.validateMedia()
                        try NSWorkspace.shared.unmountAndEjectDevice(at: volume.root)
                        return volume.name
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self else {
                            completion(result)
                            return
                        }
                        self.cancellation = nil
                        if case .success = result { self.selectedMount = nil }
                        self.refreshCachedAutomationStatus()
                        completion(result)
                    }
                }
            }
        }
    }
}
