import Foundation
import AppKit
import ApplicationServices
import Security
import Darwin

// ============================================================================
// MARK: - 跨进程开窗互斥锁与外部 AI Supervisor 租约检测
// ============================================================================

enum SwarmLauncherLock {
    static let lockPath = BrandDefaults.launcherLockPath

    /// 检测 swarm-window-launcher 是否正在前台批量开新窗（存在且含合法时间戳 < 45s 且 PID 存活；损坏/缺时间戳时 Fail-Closed 返回 false）
    static func isActive() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: lockPath),
              let data = fm.contents(atPath: lockPath),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let atNum = obj["at"] as? NSNumber else {
            return false
        }
        let nowSec = Date().timeIntervalSince1970
        let at = atNum.doubleValue
        guard at.isFinite, (nowSec - at) <= 45.0, (at - nowSec) <= 300.0 else {
            return false
        }
        if let pidNum = (obj["pid"] as? NSNumber)?.int32Value, pidNum > 0 {
            if kill(pidNum, 0) != 0 && errno == ESRCH {
                return false
            }
        }
        return true
    }
}

enum ExternalSupervisorLease {
    static var leasePath: String {
        let home = ProcessInfo.processInfo.environment[BrandDefaults.swarmHomeEnvKey]
            ?? (FileManager.default.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent(BrandDefaults.defaultSwarmHomeDirName)
        return (home as NSString).appendingPathComponent(BrandDefaults.externalSupervisorLeaseFileName)
    }

    /// 检测 swarm-dashboard 中的 Node.js AI Supervisor 是否在线值守（在线时内置 SwarmAutoResume 自动让权避免重复操作；损坏/缺时间戳时 Fail-Closed 返回 false）
    static func isActive() -> Bool {
        let fm = FileManager.default
        guard let data = fm.contents(atPath: leasePath),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let enabled = obj["enabled"] as? Bool, enabled,
              let atNum = obj["at"] as? NSNumber else {
            return false
        }
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        let atMs = atNum.doubleValue
        guard atMs.isFinite, (nowMs - atMs) <= 45_000.0, (atMs - nowMs) <= 300_000.0 else {
            return false
        }
        if let pidNum = (obj["pid"] as? NSNumber)?.int32Value, pidNum > 0 {
            if kill(pidNum, 0) != 0 && errno == ESRCH {
                return false
            }
        }
        return true
    }
}

// ============================================================================
// MARK: - 极简本机 127.0.0.1 AX 执行桥接服务（供 swarm-dashboard AI Supervisor 调用）
// ============================================================================

struct BridgeResponse {
    let statusCode: Int
    let body: [String: Any]
}

enum BridgeSafetyGuard {
    static let maxReplyLength = 600
    private static let dangerousPatterns: [(label: String, pattern: String)] = [
        ("rm_rf", #"(?:^|[\s;|&`(])rm\s+(?:(?:-[a-z]*r[a-z]*\s+-[a-z]*f|-[a-z]*f[a-z]*\s+-[a-z]*r|-[a-z]*(?:rf|fr)[a-z]*)\b|(?:--recursive\b[^\n]*--force\b|--force\b[^\n]*--recursive\b))"#),
        ("git_reset_hard", #"\bgit\s+reset\b[^\n]*--hard\b"#),
        ("git_push_force", #"\bgit\s+push\b[^\n]*(?:--force(?:-with-lease)?\b|(?:^|\s)-f\b)"#),
        ("git_clean_force", #"\bgit\s+clean\b[^\n]*-[a-z]*f"#),
        ("git_checkout_discard", #"\bgit\s+checkout\s+--(?:\s|$)"#),
        ("git_restore", #"\bgit\s+restore\b"#),
        ("git_stash", #"\bgit\s+stash\b"#),
        ("sudo", #"(?:^|[\s;|&`(])sudo\b"#),
        ("mkfs", #"\bmkfs(?:\.[a-z0-9]+)?\b"#),
        ("dd_if", #"\bdd\s+if="#),
        ("shutdown", #"(?:^|[\s;|&`(/])shutdown\b"#),
        ("reboot", #"(?:^|[\s;|&`(/])reboot\b"#),
        ("killall", #"(?:^|[\s;|&`(/])killall\b"#)
    ]

    /// Tier A 硬拦截：禁止本机 AX 桥接向 Gemini 输入框发送过长或含破坏性指令的文本（Fail-Closed）
    static func validateReplyText(_ raw: String) -> (ok: Bool, cleaned: String, reason: String) {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return (false, "", "empty_text")
        }
        guard cleaned.count <= maxReplyLength else {
            return (false, "", "text_too_long")
        }
        let normalized = cleaned
            .lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        for item in dangerousPatterns {
            if normalized.range(of: item.pattern, options: .regularExpression) != nil {
                return (false, "", "destructive_pattern:\(item.label)")
            }
        }
        return (true, cleaned, "ok")
    }
}

final class LocalAXBridgeServer {
    static let defaultPort: UInt16 = BrandDefaults.defaultBridgePort
    private static let maxBodyBytes = 262_144
    private static let maxHeaderBytes = 16_384

    private let port: UInt16
    private let token: String
    private let handler: (String, String, [String: Any]) -> BridgeResponse
    private let acceptQueue = DispatchQueue(label: "\(BrandDefaults.queueLabelPrefix).bridge.accept", qos: .utility)
    private let workerQueue = DispatchQueue(label: "\(BrandDefaults.queueLabelPrefix).bridge.worker", qos: .userInitiated, attributes: .concurrent)
    private let workerSemaphore = DispatchSemaphore(value: 8)
    private let stateLock = NSLock()

    private var listenFd: Int32 = -1
    private var running: Bool = false

    static var tokenFilePath: String {
        let home = ProcessInfo.processInfo.environment[BrandDefaults.swarmHomeEnvKey]
            ?? (FileManager.default.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent(BrandDefaults.defaultSwarmHomeDirName)
        return (home as NSString).appendingPathComponent(BrandDefaults.bridgeTokenFileName)
    }

    init(port: UInt16 = LocalAXBridgeServer.defaultPort, handler: @escaping (String, String, [String: Any]) -> BridgeResponse) {
        self.port = port
        self.token = LocalAXBridgeServer.loadOrCreateToken()
        self.handler = handler
    }

    private static func writeSecretFileAtomic0600(_ content: String, to path: String) {
        let tmpPath = "\(path).tmp.\(ProcessInfo.processInfo.processIdentifier).\(UInt32.random(in: 1000...999999))"
        let fd = open(tmpPath, O_CREAT | O_WRONLY | O_TRUNC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return }
        _ = fchmod(fd, S_IRUSR | S_IWUSR)
        let bytes = Array(content.utf8)
        var written = 0
        var writeOk = true
        while written < bytes.count {
            let n = bytes.withUnsafeBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.write(fd, base.advanced(by: written), bytes.count - written)
            }
            if n <= 0 {
                writeOk = false
                break
            }
            written += n
        }
        _ = close(fd)
        if writeOk {
            if rename(tmpPath, path) != 0 {
                _ = unlink(tmpPath)
            }
        } else {
            _ = unlink(tmpPath)
        }
    }

    private static func loadOrCreateToken() -> String {
        let fm = FileManager.default
        let path = tokenFilePath
        let dir = (path as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)

        if let existing = try? String(contentsOfFile: path, encoding: .utf8) {
            let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 32 && trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) {
                _ = chmod(path, 0o600)
                return trimmed
            }
        }

        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let fresh = bytes.map { String(format: "%02x", $0) }.joined()
        writeSecretFileAtomic0600(fresh, to: path)
        return fresh
    }

    func start() {
        Darwin.signal(SIGPIPE, SIG_IGN)
        stateLock.lock()
        if running {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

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

        stateLock.lock()
        if running {
            stateLock.unlock()
            close(fd)
            return
        }
        listenFd = fd
        running = true
        stateLock.unlock()

        Logger.log("BRIDGE", "本机 AX 桥接服务已就绪: http://127.0.0.1:\(port) (token 已写入 ~/.swarm-mcp/ax-bridge.token)")

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        stateLock.lock()
        running = false
        let fdToClose = listenFd
        listenFd = -1
        stateLock.unlock()
        if fdToClose >= 0 {
            _ = Darwin.shutdown(fdToClose, SHUT_RDWR)
            close(fdToClose)
        }
    }

    private func currentSocketState() -> (running: Bool, fd: Int32) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (running, listenFd)
    }

    private func acceptLoop() {
        while true {
            let state = currentSocketState()
            guard state.running && state.fd >= 0 else { break }

            var clientAddr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(state.fd, $0, &len)
                }
            }
            if cfd < 0 {
                if !currentSocketState().running { break }
                usleep(50_000)
                continue
            }
            if workerSemaphore.wait(timeout: .now()) == .timedOut {
                var noSigPipe: Int32 = 1
                setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                var shortTv = timeval(tv_sec: 2, tv_usec: 0)
                setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &shortTv, socklen_t(MemoryLayout<timeval>.size))
                sendJSON(cfd, status: 503, obj: ["ok": false, "error": "server_busy"])
                close(cfd)
                continue
            }
            let sem = workerSemaphore
            workerQueue.async { [weak self] in
                defer { sem.signal() }
                if let self = self {
                    self.handleClient(cfd)
                } else {
                    close(cfd)
                }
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
        var rcvTv = timeval(tv_sec: 65, tv_usec: 0)
        var sndTv = timeval(tv_sec: 95, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcvTv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTv, socklen_t(MemoryLayout<timeval>.size))

        var rawData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        var headerEndOffset: Int? = nil
        var contentLength: Int = 0
        var invalidContentLength = false
        var payloadTooLarge = false
        let sep = Data("\r\n\r\n".utf8)
        let maxTotalRead = LocalAXBridgeServer.maxHeaderBytes + LocalAXBridgeServer.maxBodyBytes

        while rawData.count < maxTotalRead {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            rawData.append(buf, count: n)
            if headerEndOffset == nil {
                if let range = rawData.range(of: sep) {
                    headerEndOffset = range.upperBound
                    let hdrStr = String(data: rawData[..<range.lowerBound], encoding: .utf8) ?? ""
                    for line in hdrStr.components(separatedBy: "\r\n") {
                        let low = line.lowercased()
                        if low.hasPrefix("content-length:") {
                            let valStr = low.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                            guard let parsedLen = Int(valStr), parsedLen >= 0 else {
                                invalidContentLength = true
                                break
                            }
                            if parsedLen > LocalAXBridgeServer.maxBodyBytes {
                                payloadTooLarge = true
                                break
                            }
                            contentLength = parsedLen
                        }
                    }
                    if invalidContentLength || payloadTooLarge { break }
                } else if rawData.count > LocalAXBridgeServer.maxHeaderBytes {
                    sendJSON(fd, status: 413, obj: ["ok": false, "error": "payload_too_large"])
                    return
                }
            }
            if let endOff = headerEndOffset, (rawData.count - endOff) >= contentLength {
                break
            }
        }

        if invalidContentLength {
            sendJSON(fd, status: 400, obj: ["ok": false, "error": "invalid_content_length"])
            return
        }
        if payloadTooLarge {
            sendJSON(fd, status: 413, obj: ["ok": false, "error": "payload_too_large"])
            return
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
        if contentLength > 0 {
            guard rawData.count >= endOff + contentLength else {
                sendJSON(fd, status: 400, obj: ["ok": false, "error": "incomplete_body"])
                return
            }
            let bodyData = rawData[endOff..<(endOff + contentLength)]
            let trimmedBody = String(data: bodyData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedBody.isEmpty {
                guard let parsed = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] else {
                    sendJSON(fd, status: 400, obj: ["ok": false, "error": "invalid_json"])
                    return
                }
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
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 409: reason = "Conflict"
        case 413: reason = "Payload Too Large"
        case 422: reason = "Unprocessable Entity"
        case 503: reason = "Service Unavailable"
        case 504: reason = "Gateway Timeout"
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
