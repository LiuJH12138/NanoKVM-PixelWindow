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
      type-text [--multiline] [--wait] [--timeout <sec>] (--text <str> | --file <path> | --stdin)
      type-secret [--wait] [--timeout <sec>] --stdin
      cancel-typing
      send-combo <ctrl-alt-del|win-l|alt-tab|print-screen|ctrl-shift-esc|win-tab|win-d|win-e|win-v|win-shift-s|alt-f4|ctrl-alt-tab>
      press-key <key> [--modifiers ctrl,shift,alt,win]
      ocr [--region x,y,w,h]
      screenshot --out <path>
      set [--view-only on|off] [--freeze on|off] [--zoom <1.0-4.0>] [--background-control on|off] [--mapping standard|macFriendly|swapCommandControl]
      reconnect-video
      reconnect-input
    \n
    """, stderr)
    exit(2)
}

private func parseBool(_ value: String) -> Bool? {
    switch value.lowercased() {
    case "on", "true", "1", "yes": return true
    case "off", "false", "0", "no": return false
    default: return nil
    }
}

private func parseRegion(_ value: String) -> AutomationRegion? {
    let parts = value.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    guard parts.count == 4 else { return nil }
    let r = AutomationRegion(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    return r.cgRect == nil ? nil : r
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
guard let cmd = args.first else { usage() }
let rest = Array(args.dropFirst())

var req = AutomationRequest(command: cmd)
var readTimeout = 30
var socketPath = AutomationProtocol.defaultSocketURL().path

func nextArg(_ list: [String], _ index: inout Int, _ flag: String) -> String {
    index += 1
    guard index < list.count else { fail("参数 \(flag) 缺少取值。", code: 2) }
    return list[index]
}

var i = 0
var useStdin = false
var filePath: String?
var positional: [String] = []
while i < rest.count {
    let arg = rest[i]
    switch arg {
    case "--socket":
        socketPath = nextArg(rest, &i, arg)
    case "--multiline":
        req.allowMultiline = true
    case "--wait":
        req.wait = true
    case "--timeout":
        let raw = nextArg(rest, &i, arg)
        guard let sec = Double(raw), sec > 0 else { fail("--timeout 必须是正数。", code: 2) }
        req.timeoutSeconds = sec
        readTimeout = Int(ceil(sec)) + 5
    case "--text":
        req.text = nextArg(rest, &i, arg)
    case "--file":
        filePath = nextArg(rest, &i, arg)
    case "--stdin":
        useStdin = true
    case "--modifiers":
        req.modifiers = nextArg(rest, &i, arg).split(separator: ",").map(String.init)
    case "--region":
        let raw = nextArg(rest, &i, arg)
        guard let region = parseRegion(raw) else { fail("--region 格式应为 x,y,w,h（归一化 0..1）。", code: 2) }
        req.region = region
    case "--out":
        req.outputPath = nextArg(rest, &i, arg)
    case "--view-only":
        guard let v = parseBool(nextArg(rest, &i, arg)) else { fail("--view-only 仅支持 on/off。", code: 2) }
        req.viewOnly = v
    case "--freeze":
        guard let v = parseBool(nextArg(rest, &i, arg)) else { fail("--freeze 仅支持 on/off。", code: 2) }
        req.frozen = v
    case "--zoom":
        let raw = nextArg(rest, &i, arg)
        guard let v = Double(raw), v >= 1.0, v <= 4.0 else { fail("--zoom 范围应为 1.0–4.0。", code: 2) }
        req.zoom = v
    case "--background-control":
        guard let v = parseBool(nextArg(rest, &i, arg)) else { fail("--background-control 仅支持 on/off。", code: 2) }
        req.backgroundControl = v
    case "--mapping":
        req.mappingMode = nextArg(rest, &i, arg)
    case "-h", "--help":
        usage()
    default:
        if arg.hasPrefix("-") { fail("未知参数：\(arg)", code: 2) }
        positional.append(arg)
    }
    i += 1
}

switch cmd {
case "status", "cancel-typing", "reconnect-video", "reconnect-input":
    break
case "type-text", "type-secret":
    if cmd == "type-secret" {
        req.isSecret = true
        req.allowMultiline = false
    }
    if useStdin {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { fail("标准输入不是有效 UTF-8 文本。", code: 2) }
        req.text = text
    } else if let filePath {
        guard cmd != "type-secret" else { fail("type-secret 仅允许 --stdin 输入，禁止从磁盘文件读取。", code: 2) }
        guard let text = try? String(contentsOfFile: filePath, encoding: .utf8) else { fail("无法读取文本文件：\(filePath)", code: 2) }
        req.text = text
    } else if req.text == nil {
        fail("\(cmd) 需要通过 --stdin、--text 或 --file 提供文本。", code: 2)
    }
    if req.wait == true && req.timeoutSeconds == nil {
        let count = req.text?.utf8.count ?? 0
        let estimate = max(20, Int(ceil(Double(count) * 0.12)) + 15)
        req.timeoutSeconds = Double(estimate)
        readTimeout = estimate + 5
    }
case "send-combo":
    guard let name = positional.first else { fail("send-combo 需要组合键名称。", code: 2) }
    req.combo = name
case "press-key":
    guard let key = positional.first else { fail("press-key 需要键名。", code: 2) }
    req.key = key
case "ocr":
    readTimeout = max(readTimeout, 30)
case "screenshot":
    guard req.outputPath != nil else { fail("screenshot 需要 --out <path>。", code: 2) }
case "set":
    break
default:
    usage()
}

let response = sendRequest(req, socketPath: socketPath, readTimeoutSeconds: readTimeout)
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys]
if let data = try? encoder.encode(response), let str = String(data: data, encoding: .utf8) {
    print(str)
}
exit(response.ok ? 0 : 1)
