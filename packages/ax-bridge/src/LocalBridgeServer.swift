import Foundation
import AppKit
import ApplicationServices
import Security
import Darwin

// ============================================================================
// MARK: - 跨进程开窗互斥锁与外部 Supervisor 租约检测
// ============================================================================

enum SwarmLauncherLock {
    static let lockPath = "/tmp/swarm-window-launcher.lock"

    /// 检测 swarm-window-launcher 是否正在前台批量开新窗（存在且 < 45s 且 PID 存活）
    static func isActive() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: lockPath) else { return false }
        let nowSec = Date().timeIntervalSince1970

        if let data = fm.contents(atPath: lockPath),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let at = obj["at"] as? Double, (nowSec - at) > 45.0 {
                return false
            }
            if let pidNum = obj["pid"] as? Int32, pidNum > 0 {
                if kill(pidNum, 0) != 0 && errno == ESRCH {
                    return false
                }
            }
            return true
        }

        if let attrs = try? fm.attributesOfItem(atPath: lockPath),
           let mtime = attrs[.modificationDate] as? Date {
            return Date().timeIntervalSince(mtime) <= 45.0
        }
        return false
    }
}

enum ExternalSupervisorLease {
    static var leasePath: String {
        let home = ProcessInfo.processInfo.environment["SWARM_MCP_HOME"]
            ?? (FileManager.default.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent(".swarm-mcp")
        return (home as NSString).appendingPathComponent("supervisor-active.json")
    }

    /// 检测 swarm-dashboard 中的 Node.js Supervisor 是否在线（在线时内置 SwarmAutoResume 自动让权避免重复操作）
    static func isActive() -> Bool {
        let fm = FileManager.default
        guard let data = fm.contents(atPath: leasePath),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let enabled = obj["enabled"] as? Bool, enabled else {
            return false
        }
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        if let atMs = obj["at"] as? Double, (nowMs - atMs) > 45_000.0 {
            return false
        }
        if let pidNum = obj["pid"] as? Int32, pidNum > 0 {
            if kill(pidNum, 0) != 0 && errno == ESRCH {
                return false
            }
        }
        return true
    }
}

// ============================================================================
// MARK: - 本机 127.0.0.1 AX 执行桥接服务（供 swarm-dashboard Supervisor 调用）
// ============================================================================

struct BridgeChatRequest {
    let conversationId: String?
    let title: String?
    let text: String?
    let force: Bool
    let returnToPrevious: Bool
}

struct BridgeResponse {
    let statusCode: Int
    let body: [String: Any]
}

enum BridgeSafetyGuard {
    static let maxReplyLength = 600
    private static let dangerousTokens: [String] = [
        "rm -rf", "rm -fr", "git reset --hard", "git push --force", "git push -f",
        "git clean -f", "git clean -fd", "git checkout --", "git restore ",
        "git stash", "sudo ", "mkfs", "dd if=", "shutdown", "reboot", "killall "
    ]

    /// 安全硬拦截：禁止本机 AX 桥接向 Gemini 输入框发送过长或含破坏性指令的文本（Fail-Closed）
    static func validateReplyText(_ raw: String) -> (ok: Bool, cleaned: String, reason: String) {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return (false, "", "empty_text")
        }
        guard cleaned.count <= maxReplyLength else {
            return (false, "", "text_too_long")
        }
        let low = cleaned.lowercased()
        for tok in dangerousTokens {
            if low.contains(tok) {
                return (false, "", "destructive_token:\(tok)")
            }
        }
        return (true, cleaned, "ok")
    }
}

final class LocalAXBridgeServer {
    static let defaultPort: UInt16 = 56433

    private let port: UInt16
    private let token: String
    private let handler: (String, String, [String: Any]) -> BridgeResponse
    private let acceptQueue = DispatchQueue(label: "com.gemini-forge.ax-bridge.bridge.accept", qos: .utility)
    private let workerQueue = DispatchQueue(label: "com.gemini-forge.ax-bridge.bridge.worker", qos: .userInitiated, attributes: .concurrent)

    private var listenFd: Int32 = -1
    private var running: Bool = false

    static var tokenFilePath: String {
        let home = ProcessInfo.processInfo.environment["SWARM_MCP_HOME"]
            ?? (FileManager.default.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent(".swarm-mcp")
        return (home as NSString).appendingPathComponent("ax-bridge.token")
    }

    init(port: UInt16 = LocalAXBridgeServer.defaultPort, handler: @escaping (String, String, [String: Any]) -> BridgeResponse) {
        self.port = port
        self.token = LocalAXBridgeServer.loadOrCreateToken()
        self.handler = handler
    }

    private static func loadOrCreateToken() -> String {
        let fm = FileManager.default
        let path = tokenFilePath
        let dir = (path as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)

        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let fresh = bytes.map { String(format: "%02x", $0) }.joined()
        try? fresh.write(toFile: path, atomically: true, encoding: .utf8)
        _ = chmod(path, 0o600)
        return fresh
    }

    func start() {
        guard !running else { return }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            Logger.log("BRIDGE-WARN", "创建本地 AX 桥接 Socket 失败 (errno=\(errno))")
            return
        }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Logger.log("BRIDGE-WARN", "绑定 127.0.0.1:\(port) 失败 (errno=\(errno))")
            close(fd)
            return
        }
        guard listen(fd, 16) == 0 else {
            Logger.log("BRIDGE-WARN", "监听 127.0.0.1:\(port) 失败 (errno=\(errno))")
            close(fd)
            return
        }

        listenFd = fd
        running = true
        Logger.log("BRIDGE", "本机 AX 桥接服务已就绪: http://127.0.0.1:\(port) (token 已写入 ~/.swarm-mcp/ax-bridge.token)")

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        running = false
        if listenFd >= 0 {
            close(listenFd)
            listenFd = -1
        }
    }

    private func acceptLoop() {
        while running && listenFd >= 0 {
            var clientAddr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFd, $0, &len)
                }
            }
            if cfd < 0 {
                if !running { break }
                usleep(50_000)
                continue
            }
            workerQueue.async { [weak self] in
                self?.handleClient(cfd)
            }
        }
    }

    private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    private func handleClient(_ fd: Int32) {
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 65, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var rawData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        var headerEndOffset: Int? = nil
        var contentLength: Int = 0
        let sep = Data("\r\n\r\n".utf8)

        while rawData.count < 262_144 {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            rawData.append(buf, count: n)
            if headerEndOffset == nil, let range = rawData.range(of: sep) {
                headerEndOffset = range.upperBound
                let hdrStr = String(data: rawData[..<range.lowerBound], encoding: .utf8) ?? ""
                for line in hdrStr.components(separatedBy: "\r\n") {
                    let low = line.lowercased()
                    if low.hasPrefix("content-length:") {
                        contentLength = Int(low.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                    }
                }
            }
            if let endOff = headerEndOffset, (rawData.count - endOff) >= contentLength {
                break
            }
        }

        guard let endOff = headerEndOffset,
              let hdrStr = String(data: rawData[..<(endOff - 4)], encoding: .utf8) else {
            sendJSON(fd, status: 400, obj: ["ok": false, "error": "Malformed HTTP request"])
            return
        }

        let lines = hdrStr.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else {
            sendJSON(fd, status: 400, obj: ["ok": false, "error": "Empty request"])
            return
        }
        let reqParts = firstLine.split(separator: " ")
        guard reqParts.count >= 2 else {
            sendJSON(fd, status: 400, obj: ["ok": false, "error": "Bad request line"])
            return
        }
        let method = String(reqParts[0]).uppercased()
        let rawPath = String(reqParts[1])
        let pathParts = rawPath.split(separator: "?", maxSplits: 1)
        let pathOnly = pathParts.first.map(String.init) ?? rawPath
        var queryParams: [String: String] = [:]
        if pathParts.count == 2 {
            for pair in pathParts[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if let k = kv.first {
                    let key = String(k).removingPercentEncoding ?? String(k)
                    let val = kv.count == 2 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : "1"
                    queryParams[key] = val
                }
            }
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let k = String(line[..<idx]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        // /health 免鉴权供探活，其余全部强制校验本机 Bearer Token
        if pathOnly != "/health" {
            let authHdr = headers["authorization"] ?? ""
            let bearer = authHdr.hasPrefix("Bearer ") ? String(authHdr.dropFirst(7)).trimmingCharacters(in: .whitespaces) : ""
            let xTok = headers["x-bridge-token"] ?? ""
            let supplied = !bearer.isEmpty ? bearer : xTok
            guard constantTimeEquals(supplied, token) else {
                sendJSON(fd, status: 401, obj: ["ok": false, "error": "Unauthorized"])
                return
            }
        }

        var bodyDict: [String: Any] = [:]
        for (k, v) in queryParams {
            bodyDict[k] = v
        }
        if contentLength > 0 && rawData.count >= endOff {
            let bodyData = rawData[endOff..<min(rawData.count, endOff + contentLength)]
            if let parsed = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                for (k, v) in parsed {
                    bodyDict[k] = v
                }
            }
        }

        let resp = handler(method, pathOnly, bodyDict)
        sendJSON(fd, status: resp.statusCode, obj: resp.body)
    }

    private func sendJSON(_ fd: Int32, status: Int, obj: [String: Any]) {
        let jsonData = (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data("{\"ok\":false}".utf8)
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 404: reason = "Not Found"
        case 409: reason = "Conflict"
        case 503: reason = "Service Unavailable"
        default: reason = "Error"
        }
        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(jsonData.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(jsonData)
        payload.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            var sent = 0
            while sent < payload.count {
                let n = send(fd, base.advanced(by: sent), payload.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}
