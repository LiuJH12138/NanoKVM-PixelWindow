import Darwin
import Foundation

/// Owner-only (`0700` dir, `0600` socket, `getpeereid` UID check) local Unix
/// domain socket server allowing zero-focus, zero-modal, zero-clipboard control
/// of NanoKVM PixelWindow by local tools such as `nanokvm-ctl`.
final class AutomationServer {
    typealias Handler = @MainActor (AutomationRequest, @escaping @Sendable (AutomationResponse) -> Void) -> Void

    let socketURL: URL
    private let handler: Handler
    private let queue = DispatchQueue(label: "local.nanokvm.automation", qos: .userInitiated)
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?

    init(socketURL: URL = AutomationProtocol.defaultSocketURL(), handler: @escaping Handler) {
        self.socketURL = socketURL
        self.handler = handler
    }

    deinit {
        stop()
    }

    @discardableResult
    func start() -> Bool {
        queue.sync {
            guard listenFD < 0 else { return true }
            let dir = socketURL.deletingLastPathComponent()
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                _ = chmod(dir.path, 0o700)
            } catch {
                return false
            }

            let path = socketURL.path
            guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else { return false }
            _ = Darwin.unlink(path)

            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            var noSigPipe: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &addr.sun_path) { buf in
                let bytes = Array(path.utf8)
                buf.copyBytes(from: bytes)
                buf[bytes.count] = 0
            }
            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindResult == 0 else {
                Darwin.close(fd)
                return false
            }
            _ = chmod(path, 0o600)
            guard Darwin.listen(fd, 16) == 0 else {
                Darwin.close(fd)
                _ = Darwin.unlink(path)
                return false
            }

            listenFD = fd
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptClients() }
            source.setCancelHandler { [fd, path] in
                Darwin.close(fd)
                _ = Darwin.unlink(path)
            }
            acceptSource = source
            source.activate()
            return true
        }
    }

    func stop() {
        queue.sync {
            if let source = acceptSource {
                acceptSource = nil
                listenFD = -1
                source.cancel()
            } else if listenFD >= 0 {
                Darwin.close(listenFD)
                listenFD = -1
                _ = Darwin.unlink(socketURL.path)
            }
        }
    }

    private func acceptClients() {
        while listenFD >= 0 {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                if errno == EINTR { continue }
                break
            }
            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            // On macOS/BSD, accepted sockets inherit O_NONBLOCK from listenFD.
            // Switch clientFD back to blocking I/O so SO_RCVTIMEO / SO_SNDTIMEO govern reads/writes.
            let clientFlags = fcntl(clientFD, F_GETFL, 0)
            if clientFlags >= 0 { _ = fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK) }
            var euid: uid_t = 0
            var egid: gid_t = 0
            guard getpeereid(clientFD, &euid, &egid) == 0, euid == geteuid() else {
                Darwin.close(clientFD)
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async { [handler] in
                Self.handleClient(fd: clientFD, handler: handler)
            }
        }
    }

    private static func handleClient(fd: Int32, handler: @escaping Handler) {
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while data.count < AutomationProtocol.maxRequestBytes {
            let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
            if n > 0 {
                data.append(contentsOf: chunk.prefix(n))
                if let nl = data.firstIndex(of: 10) {
                    data = data.prefix(nl)
                    break
                }
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }
        }

        let respond: @Sendable (AutomationResponse) -> Void = { response in
            defer { Darwin.close(fd) }
            guard let encoded = try? JSONEncoder().encode(response) else { return }
            var out = encoded
            out.append(10)
            out.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < out.count {
                    let written = Darwin.write(fd, base.advanced(by: offset), out.count - offset)
                    if written > 0 { offset += written }
                    else if written < 0 && errno == EINTR { continue }
                    else { break }
                }
            }
        }

        guard !data.isEmpty, data.count < AutomationProtocol.maxRequestBytes else {
            respond(AutomationResponse(ok: false, error: "请求为空或超过大小限制。"))
            return
        }
        guard let request = try? JSONDecoder().decode(AutomationRequest.self, from: data) else {
            respond(AutomationResponse(ok: false, error: "无效的 JSON 请求格式。"))
            return
        }

        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                handler(request, respond)
            }
        }
    }
}
