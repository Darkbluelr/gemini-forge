import Foundation
import AppKit
import ApplicationServices

// ============================================================================
// MARK: - 目标进程发现
// ============================================================================

func isBackgroundPluginOrHelperApp(_ app: NSRunningApplication, explicitTarget target: String) -> Bool {
    if app.activationPolicy == .prohibited {
        return true
    }
    let bundlePath = (app.bundleURL?.path ?? "").lowercased()
    let execPath = (app.executableURL?.path ?? "").lowercased()
    let execName = (app.executableURL?.lastPathComponent ?? "").lowercased()

    let forbiddenPathSegments = [
        ".appex",
        "/contents/plugins/",
        "/contents/helpers/",
        "/contents/xpcservices/",
        "/contents/frameworks/",
    ]
    for seg in forbiddenPathSegments {
        if bundlePath.contains(seg) || execPath.contains(seg) {
            return true
        }
    }

    if execName != target {
        let forbiddenExecHints = ["helper", "extension", "launcher", "crashpad", "xpc"]
        for hint in forbiddenExecHints {
            if execName.contains(hint) {
                return true
            }
        }
    }
    return false
}

func isEligibleTargetApp(_ app: NSRunningApplication, matching name: String) -> Bool {
    let target = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !target.isEmpty, !app.isTerminated else { return false }
    let localized = (app.localizedName ?? "").lowercased()
    let bundleId = (app.bundleIdentifier ?? "").lowercased()
    let execName = (app.executableURL?.lastPathComponent ?? "").lowercased()
    let matchesName = (localized == target || bundleId == target || execName == target)
    let matchesGeminiFamily = (target == "gemini" || target == "com.google.geminimacos") && SafetyGuard.isGeminiBundle(bundleId)
    guard matchesName || matchesGeminiFamily else { return false }
    return !isBackgroundPluginOrHelperApp(app, explicitTarget: target)
}

func findTargetApps(matching name: String) -> [NSRunningApplication] {
    let matches = NSWorkspace.shared.runningApplications.filter { app in
        isEligibleTargetApp(app, matching: name)
    }

    let regular = matches
        .filter { $0.activationPolicy == .regular }
        .sorted { $0.processIdentifier > $1.processIdentifier }
    if !regular.isEmpty { return regular }
    return matches.sorted { $0.processIdentifier > $1.processIdentifier }
}

func listRegularApps() -> [NSRunningApplication] {
    return NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular && !$0.isTerminated }
        .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
}

func runListApps() {
    print("当前运行中的桌面应用列表（可用于 --app 或 config.json 的 target_app_name）：")
    print(String(repeating: "-", count: 84))
    for app in listRegularApps() {
        let name = app.localizedName ?? "(unnamed)"
        let bid = app.bundleIdentifier ?? "(no-bundle-id)"
        let mark = SafetyGuard.isForbiddenProcess(app) ? " [安全禁止]" : ""
        print("PID: \(String(format: "%-6d", app.processIdentifier)) | Name: \(name) | BundleID: \(bid)\(mark)")
    }
}

// ============================================================================
// MARK: - --inspect 模式：极速批量 Dump UI 树、命中节点与分级安全预检
// ============================================================================

struct InspectedButton {
    let path: String
    let role: String
    let subrole: String
    let title: String
    let desc: String
    let identifier: String
    let enabled: Bool
    let resolvedLabel: String
    let labelSource: String
    let actions: [String]
    let toolName: String?
    let truncated: Bool
    let contextLog: String?
    let safety: SafetyDecision?
    let matchedTarget: Bool
}

func buildInspectReport(config: Config) -> (ok: Bool, report: String) {
    let startTime = Date()
    let maxWallSeconds: TimeInterval = 8.0
    var treeLines: [String] = []
    var headerLines: [String] = []
    var hitLines: [String] = []

    guard AXHelper.checkAccessibilityPermission(prompt: true) else {
        return (false, "[ERROR] 未获得 macOS 辅助功能权限。请在「系统设置 -> 隐私与安全性 -> 辅助功能」中勾选 \(BrandDefaults.productName)（或当前终端）后重试。")
    }

    let targetName = config.appName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !targetName.isEmpty else {
        var msg = ["[ERROR] 未设置目标应用名称。请通过 --app \"应用名\" 指定，或在 config.json 中填写 target_app_name。", "", "当前运行中的桌面应用："]
        for app in listRegularApps() {
            msg.append("  - \(app.localizedName ?? "(unnamed)") (\(app.bundleIdentifier ?? "N/A"))")
        }
        return (false, msg.joined(separator: "\n"))
    }

    let apps = findTargetApps(matching: targetName)
    guard let app = apps.first else {
        var msg = ["[ERROR] 未找到正在运行的目标应用: \"\(targetName)\"", "", "当前运行中的桌面应用："]
        for a in listRegularApps() {
            msg.append("  - \(a.localizedName ?? "(unnamed)") (\(a.bundleIdentifier ?? "N/A"))")
        }
        return (false, msg.joined(separator: "\n"))
    }

    let pid = app.processIdentifier
    headerLines.append("目标应用: \(app.localizedName ?? targetName) (PID=\(pid), BundleID=\(app.bundleIdentifier ?? "N/A"))")
    headerLines.append("运行模式: \(config.policy.mode)")

    let axRes = AXHelper.enableManualAccessibility(pid: pid, enableEnhancedUI: config.enableEnhancedUI)
    headerLines.append("设置 AXManualAccessibility=true 返回 AXError=\(axRes.manual.rawValue) (\(axRes.manual == .success ? "成功" : "非Chromium或已开启"))")
    if let enh = axRes.enhanced {
        headerLines.append("设置 AXEnhancedUserInterface=true 返回 AXError=\(enh.rawValue)")
    }

    if config.inspectWaitMs > 0 {
        Thread.sleep(forTimeInterval: Double(config.inspectWaitMs) / 1000.0)
    }

    let appElement = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(appElement, 0.8)

    let windows = AXHelper.elementsAttr(appElement, kAXWindowsAttribute)
    headerLines.append("检测到窗口数: \(windows.count)")

    let targetTitleSet = Set(config.buttonTitles.map {
        SecurityPolicy.normalizeQuotes($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    })
    let guardEngine = SafetyGuard(config: config)
    var buttons: [InspectedButton] = []
    var visited = Set<AXElementBox>()
    var nodeCount = 0
    var timedOut = false
    var contextEvaluatedCount = 0

    func dumpNode(_ element: AXUIElement, depth: Int, path: String) {
        guard depth <= config.maxDepth, nodeCount < config.maxNodes else { return }
        if Date().timeIntervalSince(startTime) > maxWallSeconds {
            timedOut = true
            return
        }
        let box = AXElementBox(element: element)
        guard !visited.contains(box) else { return }
        visited.insert(box)
        nodeCount += 1

        let snap = AXHelper.fullInspectSnapshot(element)
        let r = snap.role
        let sr = snap.subrole
        let t = AXHelper.normalizeText(snap.title, maxLength: 80)
        let d = AXHelper.normalizeText(snap.desc, maxLength: 80)
        let id = snap.identifier
        let v = AXHelper.normalizeText(snap.value, maxLength: 80)

        if !config.buttonsOnly {
            let indent = String(repeating: "  ", count: depth)
            var parts: [String] = [sr.isEmpty ? r : "\(r)(\(sr))"]
            if !snap.enabled { parts.append("[DISABLED]") }
            if !t.isEmpty { parts.append("title=\"\(t)\"") }
            if !d.isEmpty { parts.append("desc=\"\(d)\"") }
            if !id.isEmpty { parts.append("id=\"\(id)\"") }
            if !v.isEmpty && !DIRECT_BUTTON_ROLES.contains(r) { parts.append("val=\"\(v)\"") }
            treeLines.append("\(indent)• \(parts.joined(separator: " "))")
        }

        let exactTextHit =
            AXHelper.matchTargetTitle(t, in: targetTitleSet) != nil ||
            AXHelper.matchTargetTitle(d, in: targetTitleSet) != nil ||
            AXHelper.matchTargetTitle(v, in: targetTitleSet) != nil
        if exactTextHit {
            let acts = AXHelper.actionNames(element)
            hitLines.append("★ 命中目标文本节点: Path=\(path) | Role=\(r) | enabled=\(snap.enabled) | desc=\"\(d)\" | id=\"\(id)\" | actions=[\(acts.joined(separator: ","))]")
        }
        if let flaggedTitle = AXHelper.parseFlaggedConversationTitle(identifier: id, description: d, title: t) {
            hitLines.append("🚩 红旗待批准会话: title=\"\(flaggedTitle)\" | id=\"\(id)\" | desc=\"\(d)\"")
        }
        if r == "AXGroup" && AXHelper.isElicitationCardContainerLabel(desc: snap.desc, title: snap.title),
           let qCard = AXHelper.inspectElicitationCard(element, requireSignature: false) {
            let firstLabel = qCard.options.first?.label ?? "(无选项)"
            hitLines.append("❓ 澄清提问卡片: 页码=\"\(qCard.pageIndicator)\" | 选项数=\(qCard.options.count) | 已选=\(qCard.hasAnySelectedOption) | 首项=\"\(AXHelper.normalizeText(firstLabel, maxLength: 60))\" | 下一题=\(qCard.nextButton != nil) | 提交=\(qCard.submitButton != nil)")
        }

        let isBtnRole = DIRECT_BUTTON_ROLES.contains(r)
        if isBtnRole || (exactTextHit && FLEX_CLICKABLE_ROLES.contains(r)) {
            let resolved = isBtnRole
                ? AXHelper.resolvedButtonLabel(element, snap: snap)
                : (label: !t.isEmpty ? t : (!d.isEmpty ? d : v), source: "matchedText")
            let isTargetMatch = AXHelper.matchTargetTitle(resolved.label, in: targetTitleSet) != nil
            let acts = (isTargetMatch || buttons.count < 80) ? AXHelper.actionNames(element) : []

            var ctxLog: String? = nil
            var decision: SafetyDecision? = nil
            var toolName: String? = nil
            var truncated = false
            if (isTargetMatch && snap.enabled) || contextEvaluatedCount < 4 {
                let ctx = AXHelper.extractParentContext(for: element)
                ctxLog = ctx.displayTextForLog
                toolName = ctx.toolName
                truncated = ctx.appearsTruncated
                decision = guardEngine.evaluate(app: app, button: element, matchedTitle: resolved.label, context: ctx)
                contextEvaluatedCount += 1
            }

            buttons.append(InspectedButton(
                path: path,
                role: r,
                subrole: sr,
                title: t,
                desc: d,
                identifier: id,
                enabled: snap.enabled,
                resolvedLabel: resolved.label,
                labelSource: resolved.source,
                actions: acts,
                toolName: toolName,
                truncated: truncated,
                contextLog: ctxLog,
                safety: decision,
                matchedTarget: isTargetMatch
            ))
        }

        guard depth < config.maxDepth else { return }
        let kids = AXHelper.prioritizedChildren(from: snap)
        let effectiveKids = (r == "AXOutline" && kids.count > 35) ? Array(kids.prefix(35)) : kids
        for (idx, child) in effectiveKids.enumerated() {
            dumpNode(child, depth: depth + 1, path: "\(path) > child[\(idx)]")
            if nodeCount >= config.maxNodes || timedOut { break }
        }
    }

    for (idx, win) in windows.enumerated() {
        let winTitle = AXHelper.normalizeText(AXHelper.title(win), maxLength: 40)
        dumpNode(win, depth: 0, path: "AXWindow[\(idx)](\"\(winTitle)\")")
        if timedOut { break }
    }

    let elapsedMs = Int(Date().timeIntervalSince(startTime) * 1000)
    headerLines.append("扫描完成: 遍历 \(nodeCount) 个节点，耗时 \(elapsedMs)ms\(timedOut ? "（已达 8s 时限截断）" : "")")

    var out: [String] = headerLines
    out.append("\n==================== 命中目标标题 (\(config.buttonTitles.joined(separator: "/"))) 的节点 (\(hitLines.count) 个) ====================")
    if hitLines.isEmpty {
        out.append("(未发现命中目标标题的节点)")
    } else {
        out.append(contentsOf: hitLines)
    }

    out.append("\n==================== 按钮汇总 (\(buttons.count) 个，命中目标排前) ====================")
    let sortedButtons = buttons.sorted { ($0.matchedTarget ? 0 : 1) < ($1.matchedTarget ? 0 : 1) }
    for (i, btn) in sortedButtons.enumerated() {
        var block = """
        [\(i + 1)]\(btn.matchedTarget ? " ★MATCH" : "")\(btn.enabled ? "" : " [DISABLED]") Path: \(btn.path)
            AXRole: \(btn.role)\(btn.subrole.isEmpty ? "" : " (Subrole: \(btn.subrole))")
            AXTitle: "\(btn.title)" | AXDescription: "\(btn.desc)" | AXIdentifier: "\(btn.identifier)"
            解析标签: "\(btn.resolvedLabel)" (来源: \(btn.labelSource))
        """
        if let tn = btn.toolName {
            block += "\n    识别工具名: \"\(tn)\" | 截断/折叠检测: \(btn.truncated)"
        }
        if !btn.actions.isEmpty {
            block += "\n    AXActions: [\(btn.actions.joined(separator: ", "))]"
        }
        if let ctxLog = btn.contextLog {
            block += "\n    父容器上下文: \(ctxLog.isEmpty ? "(空)" : ctxLog)"
        }
        if let decision = btn.safety {
            block += "\n    安全预检: [\(decision.tier)] \(decision.allowed ? "PASS -> \(decision.reason)" : "BLOCK -> \(decision.reason)")"
        }
        out.append(block)
    }

    if !config.buttonsOnly {
        out.append("\n==================== UI 元素层级树（倒序优先底部/可见区） ====================")
        out.append(contentsOf: treeLines)
    }

    return (true, out.joined(separator: "\n"))
}

func runInspectCLI(config: Config) {
    let result = buildInspectReport(config: config)
    print(result.report)
    exit(result.ok ? 0 : 1)
}

// ============================================================================
// MARK: - 进程生命周期管理（支持目标 App 启动/重启自动重连）
// ============================================================================

final class ProcessMonitor {
    private var config: Config
    private var safetyGuard: SafetyGuard
    private let watchersLock = NSLock()
    private var watchers: [pid_t: AppWatcher] = [:]
    private let launchBusyLock = NSLock()
    private var isLaunchingWorkers: Bool = false
    private var observers: [NSObjectProtocol] = []
    private(set) var isRunning: Bool = false
    var onEvent: ((String, String, PendingReviewItem?) -> Void)?
    var onStateChanged: (() -> Void)?

    var attachedPIDs: [pid_t] {
        watchersLock.lock()
        defer { watchersLock.unlock() }
        return Array(watchers.keys).sorted()
    }

    static func parseTargetPid(_ body: [String: Any]) -> pid_t? {
        for key in ["pid", "target_pid", "targetPid"] {
            if let v = body[key] as? Int, v > 0 { return pid_t(v) }
            if let v = body[key] as? NSNumber, v.intValue > 0 { return pid_t(v.intValue) }
            if let s = body[key] as? String, let v = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)), v > 0 {
                return pid_t(v)
            }
        }
        return nil
    }

    private func primaryWatcher() -> AppWatcher? {
        watchersLock.lock()
        defer { watchersLock.unlock() }
        return watchers.values
            .filter { !$0.app.isTerminated }
            .sorted { lhs, rhs in
                let lReg = (lhs.app.activationPolicy == .regular)
                let rReg = (rhs.app.activationPolicy == .regular)
                if lReg != rReg { return lReg }
                return lhs.app.processIdentifier > rhs.app.processIdentifier
            }
            .first
    }

    private func watcherFor(targetPid: pid_t?) -> AppWatcher? {
        guard let pid = targetPid else { return primaryWatcher() }
        watchersLock.lock()
        let exact = watchers[pid]
        watchersLock.unlock()
        if let w = exact, !w.app.isTerminated {
            return w
        }
        return nil
    }

    private func attachedInstancesPayload() -> [[String: Any]] {
        watchersLock.lock()
        let activeWatchers = watchers.values.filter { !$0.app.isTerminated }
        watchersLock.unlock()
        return activeWatchers
            .sorted { lhs, rhs in
                let lReg = (lhs.app.activationPolicy == .regular)
                let rReg = (rhs.app.activationPolicy == .regular)
                if lReg != rReg { return lReg }
                let lPath = lhs.app.bundleURL?.path ?? ""
                let rPath = rhs.app.bundleURL?.path ?? ""
                if lPath != rPath { return lPath < rPath }
                return lhs.app.processIdentifier < rhs.app.processIdentifier
            }
            .map { w in
                let snap = w.snapshotUI()
                let bundlePath = w.app.bundleURL?.path ?? ""
                let appName = w.app.bundleURL?.lastPathComponent ?? (w.app.localizedName ?? config.appName)
                return [
                    "pid": Int(w.pid),
                    "bundle_id": w.app.bundleIdentifier ?? "",
                    "bundle_path": bundlePath,
                    "app_name": appName,
                    "localized_name": w.app.localizedName ?? config.appName,
                    "frontmost": w.app.isActive,
                    "open_title": String(snap.currentOpenTitle.prefix(120)),
                    "open_conversation_id": snap.currentOpenId ?? ""
                ]
            }
    }

    private func parseBoolArg(_ body: [String: Any], key: String, defaultVal: Bool) -> Bool {
        if let b = body[key] as? Bool { return b }
        if let n = body[key] as? Int { return n != 0 }
        if let s = body[key] as? String {
            let low = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if low == "1" || low == "true" || low == "yes" { return true }
            if low == "0" || low == "false" || low == "no" { return false }
        }
        return defaultVal
    }

    func handleBridgeRequest(method: String, path: String, body: [String: Any]) -> BridgeResponse {
        if method == "GET" && path == "/health" {
            return BridgeResponse(statusCode: 200, body: [
                "ok": true,
                "pid": Int(ProcessInfo.processInfo.processIdentifier),
                "authorized": AXIsProcessTrusted(),
                "attached_pids": attachedPIDs.map { Int($0) },
                "attached_instances": attachedInstancesPayload(),
                "target_app": config.appName,
                "launcher_lock_active": SwarmLauncherLock.isActive(),
                "external_supervisor_active": ExternalSupervisorLease.isActive(),
                "bridge_port": Int(LocalAXBridgeServer.defaultPort)
            ])
        }

        guard AXIsProcessTrusted() else {
            return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "accessibility_not_authorized"])
        }
        // /launch-workers delegates to swarm-window-launcher (resolves NSWorkspace Gemini instances directly)
        // so manual "启动本波" keeps working even when auto-click monitoring is paused or detached.
        if (method, path) == ("POST", "/launch-workers") {
            return handleBridgeLaunchWorkers(body: body)
        }
        let requestedPid = Self.parseTargetPid(body)
        let resolvedWatcher = watcherFor(targetPid: requestedPid)
        if let wantedPid = requestedPid, resolvedWatcher == nil {
            return BridgeResponse(statusCode: 503, body: [
                "ok": false,
                "error": "target_pid_not_attached",
                "target_pid": Int(wantedPid),
                "attached_pids": attachedPIDs.map { Int($0) }
            ])
        }
        guard let watcher = resolvedWatcher else {
            return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "target_app_not_attached"])
        }

        switch (method, path) {
        case ("GET", "/sidebar"):
            let allowScroll = parseBoolArg(body, key: "allow_scroll", defaultVal: false)
            return watcher.bridgeListSidebar(allowScroll: allowScroll)
        case ("POST", "/inspect-chat"):
            return watcher.bridgeInspectChat(
                conversationId: body["conversation_id"] as? String,
                title: body["title"] as? String,
                force: parseBoolArg(body, key: "force", defaultVal: false),
                returnToPrevious: parseBoolArg(body, key: "return_to_previous", defaultVal: true),
                allowScroll: parseBoolArg(body, key: "allow_scroll", defaultVal: true)
            )
        case ("POST", "/send-reply"):
            return watcher.bridgeSendReply(
                conversationId: body["conversation_id"] as? String,
                title: body["title"] as? String,
                text: (body["text"] as? String) ?? "",
                force: parseBoolArg(body, key: "force", defaultVal: false),
                returnToPrevious: parseBoolArg(body, key: "return_to_previous", defaultVal: true),
                dryRun: parseBoolArg(body, key: "dry_run", defaultVal: false)
            )
        case ("POST", "/clear-blue-dot"):
            return watcher.bridgeClearBlueDot(
                conversationId: body["conversation_id"] as? String,
                title: body["title"] as? String,
                force: parseBoolArg(body, key: "force", defaultVal: false),
                returnToPrevious: parseBoolArg(body, key: "return_to_previous", defaultVal: true)
            )
        case ("POST", "/launch-workers"):
            return handleBridgeLaunchWorkers(body: body)
        default:
            return BridgeResponse(statusCode: 404, body: ["ok": false, "error": "not_found", "path": path])
        }
    }

    private func allActiveWatchers() -> [AppWatcher] {
        watchersLock.lock()
        defer { watchersLock.unlock() }
        return Array(watchers.values)
    }

    private func invalidateAllSidebarCaches() {
        for w in allActiveWatchers() {
            w.invalidateSidebarCache()
        }
    }

    /// 代理运行本地 swarm-window-launcher：继承 GeminiAXBridge.app 的 macOS 辅助功能 TCC 授权，
    /// 使 launchd 常驻的 swarm-dashboard 无需给 /usr/local/bin/node 单独授 TCC 即可稳定开窗。
    private func handleBridgeLaunchWorkers(body: [String: Any]) -> BridgeResponse {
        guard let workers = body["workers"] as? [[String: Any]], !workers.isEmpty, workers.count <= 15 else {
            return BridgeResponse(statusCode: 400, body: ["ok": false, "code": "INVALID_WORKER_COUNT", "message": "workers must contain 1..15 items"])
        }
        let binPath = BrandDefaults.launcherBinaryPath
        guard FileManager.default.isExecutableFile(atPath: binPath) else {
            return BridgeResponse(statusCode: 503, body: ["ok": false, "code": "LAUNCHER_BINARY_MISSING", "message": "swarm-window-launcher not found"])
        }
        guard let payloadData = try? JSONSerialization.data(withJSONObject: body, options: []) else {
            return BridgeResponse(statusCode: 400, body: ["ok": false, "code": "INVALID_PAYLOAD", "message": "failed to encode launch payload"])
        }

        let ignoreKeyboardGuard = parseBoolArg(body, key: "ignoreKeyboardGuard", defaultVal: false)
            || parseBoolArg(body, key: "force", defaultVal: false)
        if !ignoreKeyboardGuard && AXHelper.isKeyboardActive(graceSeconds: 5.0) {
            return BridgeResponse(statusCode: 409, body: [
                "ok": false,
                "code": "USER_KEYBOARD_ACTIVE",
                "message": "检测到键盘有按键按下或 5 秒内有键盘活动，已延后拉起窗口防打断输入"
            ])
        }

        // 互斥检查：防止两个 /launch-workers 并发冲突或与外部 launcher 锁冲突
        if SwarmLauncherLock.isActive() {
            return BridgeResponse(statusCode: 409, body: [
                "ok": false,
                "code": "LAUNCHER_ALREADY_ACTIVE",
                "message": "swarm-window-launcher 正在运行，请稍后重试"
            ])
        }
        launchBusyLock.lock()
        if isLaunchingWorkers {
            launchBusyLock.unlock()
            return BridgeResponse(statusCode: 409, body: [
                "ok": false,
                "code": "LAUNCHER_ALREADY_ACTIVE",
                "message": "已有代理开窗任务正在执行，请稍后重试"
            ])
        }
        isLaunchingWorkers = true
        launchBusyLock.unlock()
        defer {
            launchBusyLock.lock()
            isLaunchingWorkers = false
            launchBusyLock.unlock()
        }

        // 若有 Watcher 正在后台切入红旗审批会话，短暂等待其完成避免与 launcher 争抢侧边栏/窗口
        let waitDeadline = Date().addingTimeInterval(2.5)
        while allActiveWatchers().contains(where: { $0.hasActiveApprovalSwitch }) && Date() < waitDeadline {
            usleep(100_000)
        }
        if !ignoreKeyboardGuard && allActiveWatchers().contains(where: { $0.hasActiveApprovalSwitch }) {
            return BridgeResponse(statusCode: 409, body: [
                "ok": false,
                "code": "APPROVAL_SWITCH_IN_PROGRESS",
                "message": "后台红旗审批切换尚未结束，已延后开窗避免界面竞态"
            ])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binPath)
        proc.arguments = ["--launch"]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["SWARM_STUCK_KEYCODES"] = AXHelper.stuckKeyCodesCSV()
        if ignoreKeyboardGuard {
            env["SWARM_IGNORE_KEYBOARD_GUARD"] = "1"
        }
        proc.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let sem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in sem.signal() }

        do {
            try proc.run()
        } catch {
            return BridgeResponse(statusCode: 500, body: ["ok": false, "code": "LAUNCHER_EXEC_FAILED", "message": error.localizedDescription])
        }

        // 先在后台队列并发排空 stdout/stderr，彻底杜绝子进程输出 >64KB 管道缓冲死锁
        let ioLock = NSLock()
        var outData = Data()
        var errData = Data()
        let ioGroup = DispatchGroup()

        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let d = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            ioLock.lock()
            outData = d
            ioLock.unlock()
            ioGroup.leave()
        }
        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let d = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            ioLock.lock()
            errData = d
            ioLock.unlock()
            ioGroup.leave()
        }

        // 使用 Swift throwing write(contentsOf:)，彻底消除子进程早退 EPIPE 触发不可捕获 ObjC NSException 崩溃
        do {
            try stdinPipe.fileHandleForWriting.write(contentsOf: payloadData)
        } catch {
            Logger.log("BRIDGE-WARN", "写入 swarm-window-launcher stdin 失败: \(error.localizedDescription)")
        }
        try? stdinPipe.fileHandleForWriting.close()

        let timeoutSec = max(45.0, Double(workers.count) * 16.0)
        if sem.wait(timeout: .now() + timeoutSec) == .timedOut {
            proc.terminate()
            _ = ioGroup.wait(timeout: .now() + 1.5)
            ioLock.lock()
            let errTail = String((String(data: errData, encoding: .utf8) ?? "").suffix(400)).trimmingCharacters(in: .whitespacesAndNewlines)
            ioLock.unlock()
            invalidateAllSidebarCaches()
            Logger.log("BRIDGE-WARN", "swarm-window-launcher 超时 (\(Int(timeoutSec))s) | stderr=\(errTail.isEmpty ? "(空)" : errTail)")
            return BridgeResponse(statusCode: 504, body: [
                "ok": false,
                "code": "LAUNCHER_TIMEOUT",
                "message": "swarm-window-launcher timed out",
                "stderr_tail": errTail
            ])
        }

        _ = ioGroup.wait(timeout: .now() + 3.0)
        ioLock.lock()
        let finalOutData = outData
        let finalErrData = errData
        ioLock.unlock()

        invalidateAllSidebarCaches()

        let errStr = String(data: finalErrData, encoding: .utf8) ?? ""
        if let parsed = try? JSONSerialization.jsonObject(with: finalOutData) as? [String: Any] {
            let ok = (parsed["ok"] as? Bool) ?? false
            Logger.log("BRIDGE-LAUNCH", "通过 AX Bridge 代理开窗完成: count=\(workers.count) ok=\(ok) code=\(parsed["code"] ?? "")")
            if ok {
                let results = (parsed["results"] as? [[String: Any]]) ?? []
                let launched = results.filter { ($0["submitted"] as? Bool) == true || ($0["status"] as? String) == "launched" }.count
                let inc = max(1, launched)
                for _ in 0..<inc {
                    onEvent?("SWARM_RESPAWNED", "代理新开 \(inc) 个窗口", nil)
                }
            }
            return BridgeResponse(statusCode: ok ? 200 : 422, body: parsed)
        }
        let outStr = String(data: finalOutData, encoding: .utf8) ?? ""
        Logger.log("BRIDGE-WARN", "AX Bridge 代理开窗异常输出: exit=\(proc.terminationStatus) err=\(errStr.prefix(240))")
        return BridgeResponse(statusCode: 500, body: [
            "ok": false,
            "code": "LAUNCHER_EXEC_FAILED",
            "message": !errStr.isEmpty ? errStr : (!outStr.isEmpty ? outStr : "exit \(proc.terminationStatus)")
        ])
    }

    init(config: Config) {
        self.config = config
        self.safetyGuard = SafetyGuard(config: config)
    }

    func resetAllRateLimits() {
        for w in allActiveWatchers() { w.resetRateLimit() }
    }

    func resetAllQuarantined() {
        for w in allActiveWatchers() { w.resetQuarantinedConversations() }
    }

    func expandAllSidebars() {
        for w in allActiveWatchers() { w.expandSidebarManually() }
    }

    func focusConversation(conversationId: String?, conversationTitle: String? = nil) {
        primaryWatcher()?.focusConversation(conversationId: conversationId, conversationTitle: conversationTitle)
    }

    var primaryUISnapshot: WatcherUISnapshot {
        primaryWatcher()?.snapshotUI() ?? WatcherUISnapshot()
    }

    var totalQuarantinedCount: Int {
        allActiveWatchers().reduce(0) { $0 + $1.quarantinedCount }
    }

    func updateConfig(_ newConfig: Config, restartIfRunning: Bool = true) {
        let wasRunning = isRunning
        stopAll()
        self.config = newConfig
        self.safetyGuard = SafetyGuard(config: newConfig)
        if wasRunning && restartIfRunning {
            start()
        }
    }

    func start() {
        guard !isRunning else { return }
        let target = config.appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            Logger.log("WAIT", "尚未设置 target_app_name，请在菜单栏「选择目标应用」或编辑 config.json。")
            onStateChanged?()
            return
        }

        isRunning = true
        Logger.log(
            "START",
            "开始监听 | TARGET_APP_NAME=\"\(target)\" | policy=\(config.policy.mode) | TARGET_BUTTON_TITLES=\(config.buttonTitles) | debounce=\(config.debounceMs)ms | dryRun=\(config.dryRun)"
        )

        attachExistingTargets()
        if watchers.isEmpty {
            Logger.log("WAIT", "目标应用 \"\(target)\" 当前未运行，等待其启动后自动挂载...")
        }

        let nc = NSWorkspace.shared.notificationCenter
        let launchObs = nc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let self = self,
                  let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            if self.matchesTarget(app) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    self.attach(app)
                    self.onStateChanged?()
                }
            }
        }

        let termObs = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let self = self,
                  let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self.watchersLock.lock()
            let removed = self.watchers.removeValue(forKey: app.processIdentifier)
            self.watchersLock.unlock()
            if let watcher = removed {
                watcher.stop()
                self.onStateChanged?()
            }
        }

        observers = [launchObs, termObs]
        onStateChanged?()
    }

    func stopAll() {
        watchersLock.lock()
        let activeWatchers = Array(watchers.values)
        watchers.removeAll()
        watchersLock.unlock()
        guard isRunning || !activeWatchers.isEmpty || !observers.isEmpty else { return }
        isRunning = false
        for obs in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        observers.removeAll()
        for watcher in activeWatchers {
            watcher.stop()
        }
        onStateChanged?()
    }

    private func matchesTarget(_ app: NSRunningApplication) -> Bool {
        return isEligibleTargetApp(app, matching: config.appName)
    }

    private func attachExistingTargets() {
        for app in findTargetApps(matching: config.appName) {
            attach(app)
        }
    }

    private func attach(_ app: NSRunningApplication) {
        guard isEligibleTargetApp(app, matching: config.appName) else { return }
        let pid = app.processIdentifier
        watchersLock.lock()
        let exists = (watchers[pid] != nil)
        watchersLock.unlock()
        guard !exists, !app.isTerminated else { return }
        let watcher = AppWatcher(app: app, config: config, safetyGuard: safetyGuard) { [weak self] kind, summary, review in
            self?.onEvent?(kind, summary, review)
        }
        if watcher.start() {
            var staleWatchers: [AppWatcher] = []
            watchersLock.lock()
            watchers[pid] = watcher
            if app.activationPolicy == .regular {
                let stalePIDs = watchers.compactMap { (k, w) -> pid_t? in
                    guard k != pid else { return nil }
                    return (w.app.isTerminated || w.app.activationPolicy != .regular) ? k : nil
                }
                for stalePID in stalePIDs {
                    if let removed = watchers.removeValue(forKey: stalePID) {
                        staleWatchers.append(removed)
                    }
                }
            }
            watchersLock.unlock()
            for stale in staleWatchers {
                stale.stop()
            }
        }
    }
}
