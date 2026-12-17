import Darwin
import Foundation

enum BatchTransferChecks {
    private struct CheckFailure: Error, CustomStringConvertible {
        let description: String
    }

    private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String,
                                line: Int = #line) throws {
        guard try condition() else { throw CheckFailure(description: "BatchTransferChecks.swift:\(line) \(message)") }
    }

    @discardableResult
    private static func rejects<T>(_ text: String, line: Int = #line, _ operation: () throws -> T) throws -> String {
        do {
            _ = try operation()
            throw CheckFailure(description: "BatchTransferChecks.swift:\(line) expected rejection: \(text)")
        } catch let problem as TransferProblem {
            try require(problem.message.contains(text), "expected \(text), got \(problem.message)", line: line)
            return problem.message
        }
    }

    static func runAll() throws {
        #if PIXELWINDOW_TEST_RUNNER
        let expected = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("run-tmp", isDirectory: true)
        try require(fm.temporaryDirectory.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path,
                    "Foundation fixtures would escape test.sh cleanup")
        #endif
        try clipboard()
        try selection()
        try confirmMount()
        try MainActor.assumeIsolated { try closeRequests() }
        try paths()
        try sandbox(copyFiles)
        try sandbox(memoryOnly)
        try sandbox(unsafeInputs)
        try sandbox(cancelAndClean)
        try sandbox(cleanupFailure)
        try sandbox(ejectionFailure)
        for point in SwapPoint.allCases {
            try sandbox { try replaceMount($0, at: point) }
        }
    }

    private static func clipboard() throws {
        let sample = "  中文，。！English\t👩🏽‍💻 e\u{301}  \r\n首行\r尾行\n  "
        let normalized = "  中文，。！English\t👩🏽‍💻 e\u{301}  \r\n首行\r\n尾行\r\n  "
        let bom = Data([0xEF, 0xBB, 0xBF])
        for (input, expected) in [(sample, normalized), ("", ""), ("\r\n\r\r\n\n", "\r\n\r\n\r\n\r\n"),
                                  ("\r", "\r\n"), ("\n", "\r\n"), ("\u{FEFF}abc\r\n", "abc\r\n")] {
            try require(ClipboardPayload.encode(input, mode: .exactUTF8) == Data(input.utf8), "exact UTF-8 changed")
            let encoded = ClipboardPayload.encode(input, mode: .legacyWindowsCRLFWithBOM)
            try require(encoded == bom + Data(expected.utf8), "CRLF or BOM mismatch")
            try require(encoded.range(of: Data([13, 13, 10])) == nil, "doubled CR")
            let again = String(decoding: encoded, as: UTF8.self)
            try require(ClipboardPayload.encode(again, mode: .legacyWindowsCRLFWithBOM) == encoded, "duplicate BOM")
        }
    }

    private static func selection() throws {
        func disk(_ path: String, _ device: UInt64, _ uuid: String?, _ free: Int64 = 5) -> VolumeDescriptor {
            VolumeDescriptor(mountPath: path, name: "中转盘", uuid: uuid, device: device,
                             availableBytes: free, totalBytes: 64_000_000_000)
        }
        let a = disk("/Volumes/USB", 1, "UUID"), b = disk("/Volumes/USB 2", 2, "UUID")
        let liveB = disk(b.mountPath, 2, "UUID", 20)
        let anonymous = disk("/Volumes/Untitled", 3, nil)
        let select = VolumeSelection.selectVolume
        try require(select([a, b, anonymous], nil, "UUID") == .ambiguous([a, b]), "UUID ambiguity")
        try require(select([a, liveB], b, "UUID") == .selected(liveB), "manual selection lost or stale capacity")
        try require(select([a, liveB], disk(b.mountPath, 5, "UUID"), "UUID") == .ambiguous([a, liveB]), "old device reused")
        try require(select([a, anonymous], nil, "uuid") == .selected(a), "saved UUID")
        try require(select([a], nil, "missing") == .savedNotFound, "silent fallback to another disk")
        try require(select([], nil, "missing") == .savedNotFound, "missing saved UUID with no disks")
        try require(select([anonymous], anonymous, nil) == .selected(anonymous), "valid anonymous mount")
        try require(select([anonymous], nil, nil) == .choose([anonymous]), "anonymous disk auto-selected")
        try require(select([], nil, nil) == .noVolumes, "empty disk list")
        // The settings sink exercises both revocation and the actual manual-save path.
        var persisted: String? = "uuid"
        var writes = [String?]()
        var policy = VolumeSelection(savedUUID: persisted) { persisted = $0; writes.append($0) }
        policy.observe([a, b])
        try require(persisted == nil && writes == [nil], "duplicate preference survived the scan")
        policy.remember(a)
        try require(persisted == nil && writes == [nil], "manual choice persisted a cloned UUID")
        try require(select([a, b], a, persisted) == .selected(a), "manual choice lost during the mount")
        policy.observe([b])
        try require(select([b], nil, persisted) == .choose([b]), "auto-selected B after ejecting clone A")
        try require(select([b], a, persisted) == .choose([b]), "stale A silently fell back to B")
        policy.remember(b)
        try require(persisted == nil, "a previously duplicated UUID became trusted after eject")
        let unique = disk("/Volumes/Unique", 4, "other")
        policy.observe([unique, a, b])
        policy.remember(unique)
        policy.observe([unique, a, b])
        try require(persisted == "other" && !policy.isDuplicate("other"), "unrelated UUID was revoked")
        policy.remember(anonymous)
        try require(persisted == nil, "anonymous manual choice retained a previous UUID")
        policy.observe([unique, disk("/Volumes/Copy", 5, "OTHER")])
        try require(policy.isDuplicate("other"), "case-only UUID conflict ignored")
        for field in ["中转盘", anonymous.mountPath, "64.0 GB", "无稳定 UUID", "重选"] {
            try require(anonymous.displayTitle.contains(field), "missing volume field \(field)")
        }
    }

    private static func confirmMount() throws {
        func disk(_ path: String = "/Volumes/USB", device: dev_t = 1, uuid: String? = "UUID",
                  media: UInt64? = 41, free: Int64 = 7) -> USBVolume {
            USBVolume(root: URL(fileURLWithPath: path, isDirectory: true), name: "TEST", uuid: uuid,
                      device: device, availableBytes: free, mediaID: media)
        }
        let original = disk()
        var choices = USBVolumeCandidates(disks: [original])
        let fresh = disk(uuid: "uuid", free: 10)
        try require(choices.confirmed(at: 0, in: [fresh])?.availableBytes == 10, "stale capacity after confirmation")
        try require(choices.confirmed(at: 0, in: []) == nil, "disconnected candidate accepted")
        for other in [disk("/Volumes/Other"), disk(device: 2), disk(uuid: "new"), disk(uuid: nil),
                      disk(media: 42), disk(media: nil)] {
            try require(choices.confirmed(at: 0, in: [other]) == nil, "replacement accepted in chooser")
        }
        choices.didUnmount(at: disk("/Volumes/Other").root)
        try require(!choices.invalidated, "unrelated unmount invalidated chooser")
        choices.didUnmount(at: original.root)
        try require(choices.confirmed(at: 0, in: [original]) == nil, "remount reused all identifiers")
        var anonymous = USBVolumeCandidates(disks: [disk(uuid: nil, media: nil)])
        try require(anonymous.confirmed(at: 0, in: [disk(uuid: nil, media: nil)]) == nil,
                    "missing mediaID accepted before unmount notification")
        let noMediaSameID = USBVolumeCandidates(disks: [disk(uuid: "SAME", media: nil)])
        try require(noMediaSameID.confirmed(at: 0, in: [disk(uuid: "SAME", media: nil)]) == nil,
                    "missing mediaID with identical path/device/UUID accepted before unmount")
        anonymous.didUnmount(at: nil)
        try require(anonymous.confirmed(at: 0, in: anonymous.disks) == nil, "unidentified unmount ignored")
    }

    @MainActor
    private static func closeRequests() throws {
        let requests = TransferCloseRequests()
        var replies = [Bool]()
        var dismissals = 0
        let cancel = requests.add(timeout: 0, onDecision: { replies.append($0) }) { dismissals += 1 }
        requests.resolve(false) // The user continued the transfer before the timeout fired.
        cancel()
        requests.resolve(true)
        try require(replies == [false] && dismissals == 0 && requests.isEmpty, "late close decision after decline")

        let first = requests.add(timeout: nil, onDecision: { replies.append($0) }) { dismissals += 1 }
        let second = requests.add(timeout: nil, onDecision: { replies.append($0) }) { dismissals += 1 }
        first()
        first()
        try require(!requests.isEmpty && dismissals == 0, "withdrew another caller's request")
        requests.resolve(true)
        second()
        try require(replies == [false, false, true] && requests.isEmpty, "repeated or lost close callback")

        let timedOut = requests.add(timeout: 0, onDecision: { replies.append($0) }) { dismissals += 1 }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while !requests.isEmpty && ProcessInfo.processInfo.systemUptime < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
        }
        try require(requests.isEmpty && dismissals == 1, "close request did not time out on the main queue")
        timedOut()
        requests.resolve(true)
        try require(replies == [false, false, true, false] && dismissals == 1 && requests.isEmpty,
                    "timeout allowed exit, leaked a prompt or replied twice")

        weak var retained: NSObject?
        do {
            let owner = NSObject()
            retained = owner
            _ = requests.add(timeout: 60, onDecision: { [owner] _ in
                withExtendedLifetime(owner) { requests.resolve(true) }
            }) {}
            requests.resolve(false)
        }
        try require(retained == nil && requests.isEmpty, "completed request retained its callback until timeout")
    }

    private static func paths() throws {
        let target = VolumeDescriptor(mountPath: "/Volumes/USB", name: "USB", uuid: nil, device: 123,
                                      availableBytes: nil, totalBytes: nil)
        func validate(_ path: String, _ device: UInt64 = 42) throws {
            try BatchPathPolicy.validateSource(path: path, device: device, target: target, relativePath: path)
        }
        for path in ["/", "/Volumes", "/Volumes/USB", "/Volumes/USB/", "/Volumes/USB/file",
                     "/Volumes/USB2/../USB", "/Volumes/USB/\u{301}data"] {
            try rejects("目标盘") { try validate(path) }
        }
        try rejects("目标盘") { try validate("/tmp/same-device", 123) }
        try validate("/Volumes/USB2")
        try validate("/Volumes/US")
        try validate("/Volumes/USB2/sample.txt")
        var used = Set<String>()
        for (name, result) in [("Report.xlsx", "Report.xlsx"), ("report.xlsx", "report (2).xlsx"),
                               ("REPORT.XLSX", "REPORT (3).XLSX"), ("README", "README"), ("ReadMe", "ReadMe (2)"),
                               ("a.tar.gz", "a.tar.gz"), ("A.tar.gz", "A.tar (2).gz"),
                               (".env", ".env"), (".ENV", ".ENV (2)"), (".env.local", ".env.local"),
                               (".env.local", ".env (2).local")] {
            try require(BatchPathPolicy.allocateName(for: name, existingLowercased: &used) == result, "name \(name)")
        }
        try rejects("docs/report.xlsx") {
            try BatchPathPolicy.checkSibling("report.xlsx", parent: "docs", existingLowercased: &used)
        }
        let reserve = BatchPathPolicy.metadataReserve
        try BatchPathPolicy.checkCapacity(requiredBytes: 10, availableBytes: reserve + 10).get()
        try BatchPathPolicy.checkCapacity(requiredBytes: 10, availableBytes: nil).get()
        try rejects("空间不足") { try BatchPathPolicy.checkCapacity(requiredBytes: 10, availableBytes: reserve + 9).get() }
        for value in [Int64.max, -1] {
            try rejects("总大小异常") { try BatchPathPolicy.checkCapacity(requiredBytes: value, availableBytes: nil).get() }
        }
        try BatchPathPolicy.validateSize(Int64(UInt32.max), isFAT32: true, relativePath: "file")
        try rejects("FAT32") { try BatchPathPolicy.validateSize(1 << 32, isFAT32: true, relativePath: "file") }
        try BatchPathPolicy.validateSize(1 << 32, isFAT32: false, relativePath: "file")
        try rejects("异常") { try BatchPathPolicy.validateSize(-1, isFAT32: false, relativePath: "file") }
        for mode in [S_IFIFO, S_IFSOCK, S_IFCHR, S_IFBLK] {
            try rejects("sub/special") { try BatchPathPolicy.validateItem(mode: mode, relativePath: "sub/special") }
        }
        let id = UUID(uuidString: "12345678-1234-1234-1234-123456789ABC")!
        try require(BatchPathPolicy.stagingName(id: id) == ".NanoKVM-\(id.uuidString).partial", "stage name")
        try require(BatchPathPolicy.batchName(id: id, date: Date(timeIntervalSince1970: 0)) ==
                    "NanoKVM-1970-01-01_00-00-00-12345678", "batch name")
    }

    private static let fm = FileManager.default
    private static let mib = 1 << 20

    private struct Fixture {
        let base: URL
        let source: URL
        let disk: URL
        var volume: USBVolume { USBVolume(root: disk, name: "TEST", uuid: nil, device: -1) }
        var large: BatchSource { .clipboard(filename: "剪贴板.txt", data: Data(repeating: 88, count: 2 * mib + 7)) }
    }

    private static func sandbox(_ body: (Fixture) throws -> Void) throws {
        let base = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("NanoKVM-BatchChecks-\(UUID().uuidString)", isDirectory: true)
        let fixture = Fixture(base: base, source: base.appendingPathComponent("source", isDirectory: true),
                              disk: base.appendingPathComponent("destination", isDirectory: true))
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try fm.createDirectory(at: fixture.source, withIntermediateDirectories: false)
            try fm.createDirectory(at: fixture.disk, withIntermediateDirectories: false)
            try body(fixture)
        } catch {
            try fm.removeItem(at: base)
            throw error
        }
        try fm.removeItem(at: base)
    }

    private static func names(_ url: URL) throws -> [String] {
        try fm.contentsOfDirectory(atPath: url.path).sorted()
    }

    private static func copyFiles(_ f: Fixture) throws {
        let folder = f.source.appendingPathComponent("资料")
        let nested = folder.appendingPathComponent("子文件夹")
        let empty = folder.appendingPathComponent("empty")
        for dir in [nested, empty] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let one = f.source.appendingPathComponent("Report.xlsx")
        let two = nested.appendingPathComponent("report.xlsx")
        let bytes = Data(repeating: 0xAC, count: 2 * mib + 53)
        try bytes.write(to: one)
        try Data([3, 4, 5]).write(to: two)
        try Data().write(to: folder.appendingPathComponent(".hidden"))
        var updates: [TransferProgress] = []
        var ejected: [URL] = []
        let batch = try USBBatch.transfer([one, two, folder], to: f.volume, validate: {},
            eject: { ejected.append($0) }, onProgress: { updates.append($0) })
        try require(ejected == [f.disk], "wrong ejection")
        try require(try names(f.disk) == [batch] && batch.hasPrefix("NanoKVM-"), "batch publication")
        let root = f.disk.appendingPathComponent(batch)
        try require(try Data(contentsOf: root.appendingPathComponent("Report.xlsx")) == bytes, "streamed contents")
        for path in ["report (2).xlsx", "资料/子文件夹/report.xlsx"] {
            try require(try Data(contentsOf: root.appendingPathComponent(path)) == Data([3, 4, 5]), "nested file \(path)")
        }
        try require(try names(root.appendingPathComponent("资料/empty")).isEmpty, "empty folder")
        try require(try Data(contentsOf: root.appendingPathComponent("资料/.hidden")).isEmpty, "empty file")
        let copying = updates.filter { $0.phase == .copying }
        try require(updates.first?.phase == .preparing && updates.last?.phase == .ejecting, "missing phases")
        try require(updates.contains { $0.phase == .publishing }, "missing publication boundary")
        try require(copying.contains { $0.completedBytes == mib && $0.currentFile == "Report.xlsx" }, "no chunk progress")
        try require(copying.last?.completedFiles == 4 && copying.last?.totalFiles == 4, "file totals")
        try require(copying.last?.totalBytes == Int64(bytes.count + 6) && copying.last?.percent == 100, "byte totals")
        for (a, b) in zip(copying, copying.dropFirst()) {
            try require(a.completedBytes <= b.completedBytes && b.completedBytes <= b.totalBytes, "non-monotonic progress")
        }
    }

    private static func memoryOnly(_ f: Fixture) throws {
        let data = Data(" 文字 🐙\r\n  \n".utf8)
        let source = BatchSource.clipboard(filename: "剪贴板.txt", data: data)
        var observedStage = false
        let batch = try USBBatch.copy([source], to: f.disk, device: -1, validate: {
            let roots = try names(f.disk)
            if let partial = roots.first, partial.hasSuffix(".partial") {
                let stage = f.disk.appendingPathComponent(partial)
                if try names(stage) == ["剪贴板.txt"] { observedStage = true }
            }
            try require(try names(f.base) == ["destination", "source"] && names(f.source).isEmpty, "plaintext intermediary")
        })
        try require(observedStage, "clipboard did not go directly to stage")
        try require(try names(f.disk) == [batch.lastPathComponent], "partial left behind")
        try require(try Data(contentsOf: batch.appendingPathComponent("剪贴板.txt")) == data, "clipboard bytes")
        let empty = try USBBatch.copy([.clipboard(filename: "empty", data: Data())], to: f.disk,
                                      device: -1, validate: {})
        try require(try Data(contentsOf: empty.appendingPathComponent("empty")).isEmpty, "zero byte payload")
    }

    private static func unsafeInputs(_ f: Fixture) throws {
        let target = f.base.appendingPathComponent("original")
        try Data("private".utf8).write(to: target)
        let nested = f.source.appendingPathComponent("nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        let link = nested.appendingPathComponent("link")
        for destination in [target, f.base.appendingPathComponent("missing")] {
            try fm.createSymbolicLink(at: link, withDestinationURL: destination)
            try rejects("符号链接") { try USBBatch.copy([link], to: f.disk, device: -1, validate: {}) }
            try rejects("source/nested/link") { try USBBatch.copy([f.source], to: f.disk, device: -1, validate: {}) }
            try fm.removeItem(at: link)
        }
        let fifo = nested.appendingPathComponent("pipe")
        try require(mkfifo(fifo.path, 0o600) == 0, "create FIFO")
        try rejects("source/nested/pipe") { try USBBatch.copy([f.source], to: f.disk, device: -1, validate: {}) }
        try fm.removeItem(at: fifo)
        for invalid in ["", "..", "/absolute", "../escape", "../\u{301}escape", "bad\0name"] {
            try rejects("无效文件名") {
                try USBBatch.copy([.clipboard(filename: invalid, data: Data())], to: f.disk, device: -1, validate: {})
            }
        }
        var st = stat()
        try require(lstat(f.disk.path, &st) == 0, "device lookup")
        try rejects("目标盘") { try USBBatch.copy([target], to: f.disk, device: st.st_dev, validate: {}) }
        try rejects("目标盘") { try USBBatch.copy([f.base], to: f.disk, device: -1, validate: {}) }
        try rejects("目标盘") { try USBBatch.copy([f.disk], to: f.disk, device: -1, validate: {}) }
        let low = USBVolume(root: f.disk, name: "TEST", uuid: nil, device: -1, availableBytes: 1)
        try rejects("空间不足") {
            try USBBatch.transfer([target], to: low, validate: {}, eject: { _ in throw CheckFailure(description: "ejected") })
        }
        // On case-sensitive test hosts both entries can coexist. Other hosts exercise checkSibling directly.
        let first = nested.appendingPathComponent("Report")
        let second = nested.appendingPathComponent("report")
        try Data().write(to: first)
        if !fm.fileExists(atPath: second.path) {
            try Data().write(to: second)
            try rejects("重名") { try USBBatch.copy([f.source], to: f.disk, device: -1, validate: {}) }
            try fm.removeItem(at: second)
        }
        var substitute = false
        try rejects("源文件") {
            try USBBatch.copy([first], to: f.disk, device: -1, validate: {
                if substitute {
                    substitute = false
                    try fm.removeItem(at: first)
                    try fm.createSymbolicLink(at: first, withDestinationURL: target)
                }
            }, onProgress: { if $0.phase == .copying && $0.currentFile.isEmpty { substitute = true } })
        }
        try require(try names(f.disk).isEmpty, "rejected input left files or published a batch")
        try require(try Data(contentsOf: target) == Data("private".utf8), "followed link")
    }

    private static func cancelAndClean(_ f: Fixture) throws {
        let nested = f.source.appendingPathComponent("nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data(repeating: 7, count: 2 * mib + 1).write(to: nested.appendingPathComponent("big"))
        for phase in [TransferProgress.Phase.preparing, .copying, .publishing] {
            let token = TransferCancellation()
            var ejected = false, atByte: Int64?
            try rejects("已取消传输") {
                try USBBatch.transfer([f.source], to: f.volume, validate: {}, eject: { _ in ejected = true },
                                      cancellation: token, onProgress: { update in
                    guard update.phase == phase, phase != .copying || update.completedBytes > 0 else { return }
                    atByte = update.completedBytes
                    token.cancel()
                })
            }
            try require(!ejected && token.isCancelled, "cancel ignored")
            if phase == .copying { try require(atByte == Int64(mib), "cancellation not at the first block") }
            try require(try names(f.disk).isEmpty, "cancel failed to clean stage")
        }
        let token = TransferCancellation()
        let cancelled = DispatchSemaphore(value: 0)
        var wrote: Int64 = 0
        var signalled = false
        try rejects("已取消传输") {
            try USBBatch.copy([f.large], to: f.disk, device: -1, validate: {}, cancellation: token, onProgress: {
                wrote = $0.completedBytes
                if wrote == mib {
                    DispatchQueue.global().async {
                        token.cancel()
                        cancelled.signal()
                    }
                    signalled = cancelled.wait(timeout: .now() + 10) == .success
                }
            })
        }
        try require(signalled && wrote == mib, "external cancel ignored between clipboard chunks")
        try require(try names(f.disk).isEmpty, "cancelled clipboard residue")
    }

    private static func cleanupFailure(_ f: Fixture) throws {
        let token = TransferCancellation()
        var planted: URL?
        let message = try rejects("暂存目录清理未完成：.NanoKVM-") {
            try USBBatch.copy([f.large], to: f.disk, device: -1, validate: {
                guard token.isCancelled, planted == nil, let stage = try names(f.disk).first else { return }
                let other = f.disk.appendingPathComponent(stage).appendingPathComponent("unrelated")
                try Data([42]).write(to: other)
                planted = other
            }, cancellation: token, onProgress: { if $0.completedBytes > 0 { token.cancel() } })
        }
        guard let planted else { throw CheckFailure(description: "cleanup fixture not installed") }
        try require(message.contains(planted.deletingLastPathComponent().lastPathComponent), "partial name missing")
        try require(try names(planted.deletingLastPathComponent()) == ["unrelated"], "wrong cleanup target")
        try require(try Data(contentsOf: planted) == Data([42]), "foreign file damaged")
    }

    private static func ejectionFailure(_ f: Fixture) throws {
        let token = TransferCancellation()
        var calls = 0, offeredCancel = false
        var cancelledAfterPublication: Bool?
        let message = try rejects("但推出失败，请在 Finder 推出后再拨到 T") {
            try USBBatch.transfer([f.large], to: f.volume, validate: {}, eject: { _ in
                calls += 1
                throw TransferProblem("模拟设备忙")
            }, cancellation: token, onProgress: {
                if $0.phase == .publishing { offeredCancel = token.canCancel }
                if $0.phase == .ejecting { cancelledAfterPublication = token.cancel() }
            })
        }
        let roots = try names(f.disk)
        try require(offeredCancel && cancelledAfterPublication == false && !token.canCancel && !token.isCancelled,
                    "stale cancellation offer was accepted after publication")
        try require(calls == 1, "late cancellation interrupted ejection")
        try require(roots.count == 1 && roots[0].hasPrefix("NanoKVM-"), "lost batch after failed ejection")
        try require(message.contains("文件已复制到「\(roots[0])」") && message.contains("模拟设备忙"), "ejection detail")
        let stored = try Data(contentsOf: f.disk.appendingPathComponent(roots[0]).appendingPathComponent("剪贴板.txt"))
        try require(stored == Data(repeating: 88, count: 2 * mib + 7), "published bytes changed")
    }

    private enum SwapPoint: CaseIterable { case beforeCreate, withinFile, beforePublish, beforeEject, notification }

    private static func replaceMount(_ f: Fixture, at point: SwapPoint) throws {
        let original = f.base.appendingPathComponent("original-disk", isDirectory: true)
        let token = TransferCancellation()
        var trigger = false, swapped = false, ejected = false
        var decoy: URL?
        let message = try rejects("原盘已断开，请勿切换至其他同名盘") {
            try USBBatch.transfer([f.large], to: f.volume, validate: {
                guard trigger, !swapped else { return }
                swapped = true
                try fm.moveItem(at: f.disk, to: original)
                try fm.createDirectory(at: f.disk, withIntermediateDirectories: false)
                let name = try names(original).first ?? "replacement"
                let directory = f.disk.appendingPathComponent(name, isDirectory: true)
                try fm.createDirectory(at: directory, withIntermediateDirectories: false)
                let sentinel = directory.appendingPathComponent("剪贴板.txt")
                try Data([19, 20]).write(to: sentinel)
                decoy = sentinel
                // Some faults are reported by the injected validator. For the others the
                // path has changed silently, with the same name and the same st_dev.
                if point == .withinFile || point == .beforeEject { throw TransferProblem.disconnected }
            }, eject: { _ in ejected = true }, cancellation: token, onProgress: { value in
                switch point {
                case .beforeCreate: trigger = value.phase == .copying && value.currentFile.isEmpty
                case .withinFile: trigger = value.phase == .copying && value.completedBytes > 0
                case .beforePublish: trigger = value.phase == .publishing
                case .beforeEject: trigger = value.phase == .ejecting
                case .notification: if value.completedBytes > 0 { token.markUnmounted() }
                }
            })
        }
        try require(!ejected, "ejected replacement")
        if point == .notification {
            try require(!swapped && message.contains("暂存目录清理未完成"), "unmount not latched")
            try require(try names(f.disk).first?.hasSuffix(".partial") == true, "unmounted batch published")
            return
        }
        guard let decoy else { throw CheckFailure(description: "swap did not fire at \(point)") }
        let parent = decoy.deletingLastPathComponent()
        try require(try names(f.disk) == [parent.lastPathComponent] && names(parent) == ["剪贴板.txt"], "replacement mutated")
        try require(try Data(contentsOf: decoy) == Data([19, 20]), "overwrote replacement file")
        let roots = try names(original)
        switch point {
        case .beforeCreate:
            try require(roots.isEmpty && !message.contains("清理未完成"), "created staging too early")
        case .withinFile, .beforePublish:
            try require(roots.count == 1 && roots[0].hasSuffix(".partial"), "published on disconnect")
            try require(message.contains("暂存目录清理未完成：\(roots[0])"), "unreported residue")
            let bytes = try Data(contentsOf: original.appendingPathComponent(roots[0]).appendingPathComponent("剪贴板.txt"))
            try require(bytes.count == (point == .withinFile ? mib : 2 * mib + 7), "continued writing after disconnect")
        case .beforeEject:
            try require(roots.count == 1 && roots[0].hasPrefix("NanoKVM-"), "failed to retain published batch")
            try require(message.contains(roots[0]) && message.contains("推出失败"), "lost post-publication warning")
        case .notification: break
        }
    }
}
