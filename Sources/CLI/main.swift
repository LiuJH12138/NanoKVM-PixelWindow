import Darwin
import Foundation

private func fail(_ message: String, code: Int32 = 1) -> Never {
    let payload = AutomationResponse(ok: false, error: message)
    if let data = try? JSONEncoder().encode(payload), let str = String(data: data, encoding: .utf8) {
        print(str)
    } else {
        fputs("{\"ok\":false,\"error\":\"unknown\"}\n", stderr)
    }
    exit(code)
}

private func usage() -> Never {
    fputs("""
    用法: nanokvm-ctl <command> [options]

    零打扰本地控制命令（不抢前台焦点、不弹窗、不触碰用户剪贴板）：
      status
      wait-ready [--timeout-ms <100..60000>] [--allow-locked]
      wait-change [--region x,y,w,h | --region-px x,y,w,h] [--timeout-ms <ms>] [--poll-ms <ms>] [--threshold <0..1>] [后置观测参数]
      wait-stable [--region x,y,w,h | --region-px x,y,w,h] [--timeout-ms <ms>] [--poll-ms <ms>] [--stable-ms <ms>] [--threshold <0..1>] [后置观测参数]
      move --x <n> --y <n> [--norm] [后置观测参数]
      click --x <n> --y <n> [--norm] [--button left|right|middle] [--count 1|2|3] [--modifiers ctrl,shift,alt] [后置观测参数]
      double-click --x <n> --y <n> [--norm] [--button left|right|middle] [--modifiers ctrl,shift,alt] [后置观测参数]
      right-click --x <n> --y <n> [--norm] [--count 1|2|3] [--modifiers ctrl,shift,alt] [后置观测参数]
      drag --from-x <n> --from-y <n> --to-x <n> --to-y <n> [--norm] [--button left|right] [--steps <n>] [--duration-ms <ms>] [后置观测参数]
      scroll [--x <n> --y <n>] [--norm] --delta <int> [--repeat <n>] [后置观测参数]
      type-text [--unicode | --mode ascii|alt-gbk] [--multiline] [--wait] [--timeout <sec>] (--text <str> | --file <path> | --stdin) [后置观测参数]
      type-pinyin [--commit space|enter|none] [--multiline] [--wait] [--timeout <sec>] (--text <str> | --file <path> | --stdin) [后置观测参数]
      type-secret [--wait] [--timeout <sec>] --stdin
      cancel-typing
      send-combo <ctrl-alt-del|win-l|alt-tab|print-screen|ctrl-shift-esc|win-tab|win-d|win-e|win-v|win-shift-s|alt-f4|ctrl-alt-tab|win-space|ctrl-space|alt-shift|win-r> [后置观测参数]
      press-key <key|shift|lshift|rshift|ctrl|alt> [--modifiers ctrl,shift,alt,win] [后置观测参数]
      batch|run (--stdin | --file <path> | --json <str>) [--stop-on-error on|off] [--timeout <sec>]
      ocr [--region x,y,w,h | --region-px x,y,w,h] [--boxes] [--level accurate|fast]
      screenshot (--out|-o|--output <path> | <path>) [--region x,y,w,h | --region-px x,y,w,h] [--max-dim <px>] [--format png|jpeg] [--quality <0.1..1.0>]
      usb-status
      usb-send-text (--text <str> | --file <path> | --stdin) [--filename <name>] [--crlf-bom] [--no-eject] [--volume <name|path>]
      usb-send-files <path1> [path2 ...] [--no-eject] [--volume <name|path>]
      usb-eject [--volume <name|path>]
      set [--view-only on|off] [--freeze on|off] [--zoom <1.0-4.0>] [--background-control on|off] [--mapping standard|macFriendly|swapCommandControl]
      reconnect-video
      reconnect-input
      install-cli [--dir <path>]

    通用选项：
      --quiet / --compact / -q        成功时仅输出精简结果 JSON；失败时保留完整诊断
      --allow-locked                  本机 Mac 锁屏时允许强制执行交互动作（默认阻止盲操作）

    坐标与区域口径：
      鼠标命令默认使用原始视频帧像素坐标（0..<videoWidth, 0..<videoHeight）；加 --norm 切换为 0..1 归一化坐标。
      --region / --after-region 自动兼容 0..1 归一化坐标及 >1 的原始像素坐标；也可用 --region-px / --after-region-px 显式指定像素坐标。
      scroll 省略 --x/--y 时，默认在当前指针位置（尚无记录时为画面中心）滚动；--delta 正数向上、负数向下。

    后置观测参数（支持所有键鼠交互命令及 wait-change / wait-stable）：
      --after-delay-ms <0..10000>     动作完成后等待画面更新（交互命令指定截图/OCR 时默认 150ms）
      --after-screenshot <path>       等待后保存截图（支持 --after-region / --max-dim / --format / --quality）
      --after-ocr                     等待后执行离线 OCR（支持 --after-region / --boxes / --level）
    \n
    """, stderr)
    exit(2)
}

private struct InstallCLIResponse: Codable {
    let ok: Bool
    let error: String?
    let installedPath: String?
    let targetPath: String?
    let inPath: Bool?
}

private func installCLISymlink(directory rawDir: String?) -> Never {
    let fm = FileManager.default
    let targetDir: URL
    if let rawDir, !rawDir.isEmpty {
        let expanded = (rawDir as NSString).expandingTildeInPath
        targetDir = URL(fileURLWithPath: expanded, isDirectory: true)
    } else {
        targetDir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true)
    }
    let selfPath = CommandLine.arguments.first ?? ""
    let resolvedSelf: String
    if let rp = realpath(selfPath, nil) {
        resolvedSelf = String(cString: rp)
        free(rp)
    } else {
        resolvedSelf = URL(fileURLWithPath: selfPath).standardizedFileURL.path
    }
    let linkURL = targetDir.appendingPathComponent("nanokvm-ctl")
    do {
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: linkURL.path) || (try? fm.attributesOfItem(atPath: linkURL.path)) != nil {
            try fm.removeItem(at: linkURL)
        }
        try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: resolvedSelf)
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let pathDirs = pathEnv.split(separator: ":").map { URL(fileURLWithPath: String($0)).standardizedFileURL.path }
        let inPath = pathDirs.contains(targetDir.standardizedFileURL.path)
        let res = InstallCLIResponse(ok: true, error: nil, installedPath: linkURL.path,
                                     targetPath: resolvedSelf, inPath: inPath)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(res), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
        exit(0)
    } catch {
        let res = InstallCLIResponse(ok: false, error: "安装 nanokvm-ctl 软链失败：\(error.localizedDescription)",
                                     installedPath: linkURL.path, targetPath: resolvedSelf, inPath: nil)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(res), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
        exit(1)
    }
}

private func sendRequest(_ request: AutomationRequest, socketPath: String, readTimeoutSeconds: Int) -> AutomationResponse {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { fail("无法创建本地 socket。") }
    defer { Darwin.close(fd) }

    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var sendTV = timeval(tv_sec: 5, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTV, socklen_t(MemoryLayout<timeval>.size))
    var recvTV = timeval(tv_sec: max(5, readTimeoutSeconds), tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &recvTV, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    guard socketPath.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else {
        fail("控制 socket 路径过长。")
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        let bytes = Array(socketPath.utf8)
        buf.copyBytes(from: bytes)
        buf[bytes.count] = 0
    }
    let connected = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else {
        fail("无法连接到运行中的 NanoKVM 原生窗口（\(socketPath)）。请先确认应用已启动。")
    }

    guard var payload = try? JSONEncoder().encode(request) else {
        fail("请求编码失败。")
    }
    payload.append(10)
    let sentOK = payload.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return false }
        var offset = 0
        while offset < payload.count {
            let n = Darwin.write(fd, base.advanced(by: offset), payload.count - offset)
            if n > 0 { offset += n }
            else if n < 0 && errno == EINTR { continue }
            else { return false }
        }
        return true
    }
    guard sentOK else { fail("向 NanoKVM 发送控制请求失败。") }
    _ = Darwin.shutdown(fd, SHUT_WR)

    var responseData = Data()
    var buf = [UInt8](repeating: 0, count: 8192)
    while true {
        let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
        if n > 0 {
            responseData.append(contentsOf: buf.prefix(n))
            if let nl = responseData.firstIndex(of: 10) {
                responseData = responseData.prefix(nl)
                break
            }
        } else if n == 0 {
            break
        } else if errno == EINTR {
            continue
        } else {
            fail("等待 NanoKVM 响应超时或读取失败。")
        }
    }

    guard let decoded = try? JSONDecoder().decode(AutomationResponse.self, from: responseData) else {
        fail("无法解析 NanoKVM 返回结果。")
    }
    return decoded
}

let args = Array(CommandLine.arguments.dropFirst())
let parsed = AutomationCLIParser.parse(args)
switch parsed {
case .help:
    usage()
case .installCLI(let dir):
    installCLISymlink(directory: dir)
case .failure(let message):
    fail(message, code: 2)
case .request(let req, let socketPath, let readTimeout, let compactOutput):
    let response = sendRequest(req, socketPath: socketPath, readTimeoutSeconds: readTimeout)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    if compactOutput && response.ok {
        let compact = response.compactPayload()
        if let data = try? encoder.encode(compact), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    } else if let data = try? encoder.encode(response), let str = String(data: data, encoding: .utf8) {
        print(str)
    }
    exit(response.ok ? 0 : 1)
}
