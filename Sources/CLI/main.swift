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
      move --x <n> --y <n> [--norm] [后置观测参数]
      click --x <n> --y <n> [--norm] [--button left|right|middle] [--count 1|2|3] [--modifiers ctrl,shift,alt] [后置观测参数]
      double-click --x <n> --y <n> [--norm] [--button left|right|middle] [--modifiers ctrl,shift,alt] [后置观测参数]
      right-click --x <n> --y <n> [--norm] [--count 1|2|3] [--modifiers ctrl,shift,alt] [后置观测参数]
      drag --from-x <n> --from-y <n> --to-x <n> --to-y <n> [--norm] [--button left|right] [--steps <n>] [--duration-ms <ms>] [后置观测参数]
      scroll [--x <n> --y <n>] [--norm] --delta <int> [--repeat <n>] [后置观测参数]
      type-text [--multiline] [--wait] [--timeout <sec>] (--text <str> | --file <path> | --stdin) [后置观测参数]
      type-secret [--wait] [--timeout <sec>] --stdin
      cancel-typing
      send-combo <ctrl-alt-del|win-l|alt-tab|print-screen|ctrl-shift-esc|win-tab|win-d|win-e|win-v|win-shift-s|alt-f4|ctrl-alt-tab> [后置观测参数]
      press-key <key> [--modifiers ctrl,shift,alt,win] [后置观测参数]
      ocr [--region x,y,w,h] [--boxes]
      screenshot --out <path> [--region x,y,w,h]
      set [--view-only on|off] [--freeze on|off] [--zoom <1.0-4.0>] [--background-control on|off] [--mapping standard|macFriendly|swapCommandControl]
      reconnect-video
      reconnect-input

    坐标口径：
      默认使用原始视频帧像素坐标（0..<videoWidth, 0..<videoHeight）；加 --norm 切换为 0..1 归一化左上角坐标。
      scroll 省略 --x/--y 时，默认在当前指针位置（尚无记录时为画面中心）滚动；--delta 正数向上、负数向下。

    后置观测参数（支持 move/click/double-click/right-click/drag/scroll/press-key/send-combo/type-text）：
      --after-delay-ms <0..10000>     动作完成后等待画面更新（指定截图或 OCR 时默认 150ms）
      --after-screenshot <path>       等待后保存截图 PNG（可配合 --after-region）
      --after-ocr                     等待后执行离线 OCR（可配合 --after-region 与 --boxes）
      --after-region x,y,w,h          后置截图/OCR 归一化裁剪区域（0..1）
    \n
    """, stderr)
    exit(2)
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
case .failure(let message):
    fail(message, code: 2)
case .request(let req, let socketPath, let readTimeout):
    let response = sendRequest(req, socketPath: socketPath, readTimeoutSeconds: readTimeout)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    if let data = try? encoder.encode(response), let str = String(data: data, encoding: .utf8) {
        print(str)
    }
    exit(response.ok ? 0 : 1)
}
