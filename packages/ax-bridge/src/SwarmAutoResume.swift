import Foundation
import AppKit
import ApplicationServices

// ============================================================================
// MARK: - Swarm 断点续跑配置 (config.json -> "swarm_auto_resume")
// ============================================================================

struct SwarmAutoResumeConfig: Codable {
    /// 总开关：是否在后台巡检并自动续跑中断的 Swarm Worker 会话
    var enabled: Bool?
    /// 额外指定的 .swarm 目录列表（此外会自动读取 ~/.swarm-mcp/projects.json 里的全部项目）
    var swarm_board_roots: [String]?
    /// 后台巡检间隔（秒，默认 15s）
    var scan_interval_sec: Int?
    /// 侧边栏显示已停止后等待多久才判定为真正中断（秒，默认 25s，避开正常换轮抖动）
    var stopped_grace_sec: Int?
    /// 同一任务两次自动续跑的最小冷却间隔（秒，默认 180s）
    var cooldown_per_task_sec: Int?
    /// 同一任务最多自动续跑次数（默认 3 次，防死循环烧额度）
    var max_resumes_per_task: Int?
    /// 切到后台中断会话前，要求用户在目标应用上的键鼠空闲秒数（默认 8s）
    var idle_before_resume_sec: Int?
    /// 自动发送的默认续跑文本（默认 "继续"）
    var default_reply_text: String?
    /// 新解锁 RUNNABLE 任务时，是否直接开新干净窗口接力（默认 true，彻底避免老长会话触发 POLICY_DECISION_DENY）
    var respawn_fresh_window_for_new_tasks: Bool?
    /// 单看板最大并发 Worker 数（默认 4，达到上限不再开新窗）
    var max_concurrent_workers_per_board: Int?
    /// 单看板最多自动开新窗次数熔断（默认 6 次，可在菜单栏重置）
    var max_respawns_per_board: Int?
    /// 同一看板两次自动开新窗的最小冷却间隔秒数（默认 60s）
    var respawn_cooldown_sec: Int?
    /// 开新窗口前要求键鼠空闲秒数（默认 12s，防打断用户输入）
    var idle_before_respawn_sec: Int?
    /// 老会话寿命上限：最多复用干满 N 个任务（默认 2，超过即退役不再唤醒）
    var max_tasks_per_session: Int?
    /// 兼容降级开关：关闭「换新窗口」时是否允许唤醒年轻空闲老会话（默认 false）
    var wake_idle_swarm_workers: Bool?
    /// 唤醒空闲 Worker 时发送的自定义提示词（留空则自动生成不带 --task 的 swarmctl claim 唤醒词）
    var wakeup_reply_text: String?
    /// 是否巡检并清理蓝点（准备就绪）会话（含普通蓝点中断续跑 + 已完工 Swarm 蓝点体检清点，默认 true）
    var resume_blue_dot_general_chats: Bool?
    /// 是否允许后台自动分段滚动侧边栏 AXScrollBar 查找屏幕外的 Worker 和蓝点会话（默认 true）
    var auto_scroll_sidebar: Bool?
    /// 是否启用外部中转站 AI 二审判断（false 时仅使用本地确定性规则）
    var llm_enabled: Bool?
    /// OpenAI 兼容中转站 Base URL（如 https://api.example.com/v1 或完整 /chat/completions 地址）
    var llm_base_url: String?
    /// 中转站 API Key（仅存于本机 config.json）
    var llm_api_key: String?
    /// 中转站模型名（如 gemini-2.5-flash / gpt-4o-mini / deepseek-chat）
    var llm_model: String?
    /// 推理强度（OpenAI 兼容 reasoning_effort：空=不传，支持 none / minimal / low / medium / high / xhigh）
    var llm_reasoning_effort: String?
    /// 中转站请求超时秒数（默认 30s）
    var llm_timeout_sec: Int?

    static func defaultConfig() -> SwarmAutoResumeConfig {
        return SwarmAutoResumeConfig(
            enabled: false,
            swarm_board_roots: [],
            scan_interval_sec: 15,
            stopped_grace_sec: 25,
            cooldown_per_task_sec: 180,
            max_resumes_per_task: 3,
            idle_before_resume_sec: 8,
            default_reply_text: "继续",
            respawn_fresh_window_for_new_tasks: true,
            max_concurrent_workers_per_board: 4,
            max_respawns_per_board: 6,
            respawn_cooldown_sec: 60,
            idle_before_respawn_sec: 12,
            max_tasks_per_session: 2,
            wake_idle_swarm_workers: false,
            wakeup_reply_text: "",
            resume_blue_dot_general_chats: false,
            auto_scroll_sidebar: true,
            llm_enabled: false,
            llm_base_url: "",
            llm_api_key: "",
            llm_model: "",
            llm_reasoning_effort: "",
            llm_timeout_sec: 30
        )
    }

    var isEnabled: Bool { enabled ?? false }
    var isRespawnFreshWindowEnabled: Bool { respawn_fresh_window_for_new_tasks ?? true }
    var maxConcurrentWorkersPerBoard: Int { max(1, min(8, max_concurrent_workers_per_board ?? 4)) }
    var maxRespawnsPerBoard: Int { max(1, min(20, max_respawns_per_board ?? 6)) }
    var respawnCooldownSec: TimeInterval { TimeInterval(max(20, respawn_cooldown_sec ?? 60)) }
    var idleBeforeRespawnSec: TimeInterval { TimeInterval(max(0, idle_before_respawn_sec ?? 12)) }
    var maxTasksPerSession: Int { max(1, min(6, max_tasks_per_session ?? 2)) }
    var isWakeIdleSwarmWorkersEnabled: Bool { wake_idle_swarm_workers ?? false }
    var isBlueDotGeneralChatsEnabled: Bool { resume_blue_dot_general_chats ?? false }
    var isAutoScrollSidebarEnabled: Bool { auto_scroll_sidebar ?? true }
    var customWakeupReplyText: String {
        (wakeup_reply_text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var scanIntervalSec: TimeInterval { TimeInterval(max(5, scan_interval_sec ?? 15)) }
    var stoppedGraceSec: TimeInterval { TimeInterval(max(5, stopped_grace_sec ?? 25)) }
    var cooldownPerTaskSec: TimeInterval { TimeInterval(max(30, cooldown_per_task_sec ?? 180)) }
    var maxResumesPerTask: Int { max(1, min(10, max_resumes_per_task ?? 3)) }
    var idleBeforeResumeSec: TimeInterval { TimeInterval(max(0, idle_before_resume_sec ?? 8)) }
    var replyText: String {
        let trimmed = (default_reply_text ?? "继续").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "继续" : String(trimmed.prefix(80))
    }
    var isLLMEnabled: Bool { llm_enabled ?? false }
    var llmBaseURL: String { (llm_base_url ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    var llmApiKey: String { (llm_api_key ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    var llmModel: String { (llm_model ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    var llmReasoningEffort: String {
        let norm = (llm_reasoning_effort ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowed: Set<String> = ["none", "minimal", "low", "medium", "high", "xhigh"]
        return allowed.contains(norm) ? norm : ""
    }
    var llmTimeoutSec: TimeInterval { TimeInterval(max(5, min(90, llm_timeout_sec ?? 30))) }

    var isLLMConfigured: Bool {
        !llmBaseURL.isEmpty && !llmApiKey.isEmpty && !llmModel.isEmpty
    }

    var resolvedChatCompletionsURL: URL? {
        var raw = llmBaseURL
        while raw.hasSuffix("/") { raw.removeLast() }
        guard !raw.isEmpty else { return nil }
        if !raw.hasPrefix("http://") && !raw.hasPrefix("https://") {
            raw = "https://\(raw)"
        }
        let low = raw.lowercased()
        if low.hasSuffix("/chat/completions") {
            return URL(string: raw)
        }
        if low.hasSuffix("/v1") || low.hasSuffix("/v1beta/openai") {
            return URL(string: "\(raw)/chat/completions")
        }
        return URL(string: "\(raw)/v1/chat/completions")
    }
}

// ============================================================================
// MARK: - 第一级：Swarm 看板本地状态扫描器（100% 确定性地面真相）
// ============================================================================

struct SwarmInProgressTask {
    let boardFile: String
    let swarmName: String
    let projectPath: String
    let taskId: Int
    let taskTitle: String
    let assignee: String
    let updatedAt: String

    var trackingKey: String {
        "\(boardFile)#\(taskId)@\(assignee.lowercased())"
    }
}

struct SwarmRunnableTask {
    let boardFile: String
    let swarmName: String
    let projectPath: String
    let taskId: Int
    let taskTitle: String
    let priority: Int
}

struct SwarmBoardSnapshot {
    let boardFile: String
    let swarmName: String
    let projectPath: String
    let inProgressTasks: [SwarmInProgressTask]
    let runnableTasks: [SwarmRunnableTask]
    let knownWorkerNames: Set<String>
    let completedCountByWorker: [String: Int]

    var runnableSignature: String {
        runnableTasks.map { String($0.taskId) }.sorted().joined(separator: ",")
    }

    func completedCount(for workerName: String) -> Int {
        return completedCountByWorker[workerName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? 0
    }
}

final class SwarmBoardScanner {
    private struct CachedBoard {
        let mtime: Date
        let snapshot: SwarmBoardSnapshot?
    }

    private var cache: [String: CachedBoard] = [:]

    func discoverBoardFiles(extraRoots: [String]) -> [String] {
        let fm = FileManager.default
        var swarmDirs = Set<String>()

        for raw in extraRoots {
            let expanded = SecurityPolicy.expandAndNormalizePath(raw)
            guard !expanded.isEmpty else { continue }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                if expanded.hasSuffix("/.swarm") {
                    swarmDirs.insert(expanded)
                } else {
                    let sub = (expanded as NSString).appendingPathComponent(".swarm")
                    if fm.fileExists(atPath: sub, isDirectory: &isDir), isDir.boolValue {
                        swarmDirs.insert(sub)
                    } else {
                        swarmDirs.insert(expanded)
                    }
                }
            }
        }

        // 自动读取 ~/.swarm-mcp/projects.json 登记的全部项目根目录
        let swarmHome = ProcessInfo.processInfo.environment["SWARM_MCP_HOME"]
            ?? (fm.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent(".swarm-mcp")
        let projectsFile = (swarmHome as NSString).appendingPathComponent("projects.json")
        if let data = fm.contents(atPath: projectsFile),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (_, val) in obj {
                if let entry = val as? [String: Any], let proj = entry["project"] as? String {
                    let norm = SecurityPolicy.expandAndNormalizePath(proj)
                    let sdir = (norm as NSString).appendingPathComponent(".swarm")
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: sdir, isDirectory: &isDir), isDir.boolValue {
                        swarmDirs.insert(sdir)
                    }
                }
            }
        }

        let internalFiles: Set<String> = [
            "projects.json", "clients.json", "hooks-seen.json", "update-check.json", "recent-launches.json"
        ]
        var boardFiles: [String] = []
        for dir in swarmDirs.sorted() {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".json") && !internalFiles.contains(item) {
                boardFiles.append((dir as NSString).appendingPathComponent(item))
            }
        }
        return boardFiles
    }

    func scanBoards(extraRoots: [String]) -> [SwarmBoardSnapshot] {
        let fm = FileManager.default
        let files = discoverBoardFiles(extraRoots: extraRoots)
        var out: [SwarmBoardSnapshot] = []

        for file in files {
            guard let attrs = try? fm.attributesOfItem(atPath: file),
                  let mtime = attrs[.modificationDate] as? Date else { continue }
            if let hit = cache[file], hit.mtime == mtime {
                if let snap = hit.snapshot { out.append(snap) }
                continue
            }
            let parsed = parseBoardFile(file)
            cache[file] = CachedBoard(mtime: mtime, snapshot: parsed)
            if let snap = parsed { out.append(snap) }
        }
        return out
    }

    func activeInProgressTasks(extraRoots: [String]) -> [SwarmInProgressTask] {
        return scanBoards(extraRoots: extraRoots).flatMap { $0.inProgressTasks }
    }

    private func parseBoardFile(_ filePath: String) -> SwarmBoardSnapshot? {
        guard let data = FileManager.default.contents(atPath: filePath),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tasksArr = root["tasks"] as? [[String: Any]] else {
            return nil
        }
        let swarmName = (root["swarm"] as? String)
            ?? ((filePath as NSString).lastPathComponent as NSString).deletingPathExtension
        let projectPath = (root["project"] as? String) ?? ""

        var knownWorkers = Set<String>()
        if let agents = root["agents"] as? [String: Any] {
            for (agentKey, rawVal) in agents {
                let info = rawVal as? [String: Any]
                let role = ((info?["role"] as? String) ?? "").lowercased()
                let name = ((info?["name"] as? String) ?? agentKey).trimmingCharacters(in: .whitespacesAndNewlines)
                if role != "manager" && name.lowercased() != "manager" && !name.isEmpty {
                    knownWorkers.insert(name)
                }
            }
        }

        var doneIds = Set<Int>()
        var completedByWorker: [String: Int] = [:]
        for t in tasksArr {
            let status = (t["status"] as? String) ?? ""
            let assigneeClean = (t["assignee"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if status == "done", let tid = t["id"] as? Int {
                doneIds.insert(tid)
                if !assigneeClean.isEmpty && assigneeClean.lowercased() != "manager" {
                    let key = assigneeClean.lowercased()
                    completedByWorker[key] = (completedByWorker[key] ?? 0) + 1
                }
            }
            if !assigneeClean.isEmpty && assigneeClean.lowercased() != "manager" {
                knownWorkers.insert(assigneeClean)
            }
        }

        var inProgress: [SwarmInProgressTask] = []
        var runnable: [SwarmRunnableTask] = []

        for t in tasksArr {
            let status = (t["status"] as? String) ?? ""
            let taskId = (t["id"] as? Int) ?? 0
            let title = (t["title"] as? String) ?? "Task #\(taskId)"
            let assignee = (t["assignee"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let updatedAt = (t["updatedAt"] as? String) ?? ""

            if status == "in_progress", !assignee.isEmpty {
                inProgress.append(SwarmInProgressTask(
                    boardFile: filePath,
                    swarmName: swarmName,
                    projectPath: projectPath,
                    taskId: taskId,
                    taskTitle: title,
                    assignee: assignee,
                    updatedAt: updatedAt
                ))
            } else if status == "todo", assignee.isEmpty, taskId > 0 {
                let deps = (t["dependsOn"] as? [Int]) ?? []
                if deps.allSatisfy({ doneIds.contains($0) }) {
                    let prio = (t["priority"] as? Int) ?? 0
                    runnable.append(SwarmRunnableTask(
                        boardFile: filePath,
                        swarmName: swarmName,
                        projectPath: projectPath,
                        taskId: taskId,
                        taskTitle: title,
                        priority: prio
                    ))
                }
            }
        }

        runnable.sort {
            if $0.priority != $1.priority { return $0.priority > $1.priority }
            return $0.taskId < $1.taskId
        }

        return SwarmBoardSnapshot(
            boardFile: filePath,
            swarmName: swarmName,
            projectPath: projectPath,
            inProgressTasks: inProgress,
            runnableTasks: runnable,
            knownWorkerNames: knownWorkers,
            completedCountByWorker: completedByWorker
        )
    }
}

// ============================================================================
// MARK: - 侧边栏深扫与后台自动滚动查找器（突破屏幕可视区限制，支持蓝点定位）
// ============================================================================

struct DeepSidebarEntry {
    let info: SidebarConversationInfo
    let element: AXUIElement
    let scrollPosition: Double?
}

enum SwarmSidebarScanner {
    /// 查找侧边栏 AXScrollArea、AXOutline 及其垂直 AXScrollBar
    static func findSidebarContainers(in windows: [AXUIElement]) -> (scrollArea: AXUIElement?, outline: AXUIElement, scrollBar: AXUIElement?)? {
        for win in windows {
            var stack: [(AXUIElement, Int)] = [(win, 0)]
            var visited = 0
            while let (node, depth) = stack.popLast() {
                visited += 1
                if visited > 450 { break }
                let role = AXHelper.role(node)
                if role == "AXScrollArea" {
                    let kids = AXHelper.elementsAttr(node, kAXChildrenAttribute)
                    if let outline = kids.first(where: { AXHelper.role($0) == "AXOutline" }) {
                        let vBar = findVerticalScrollBar(in: kids)
                        return (node, outline, vBar)
                    }
                    continue
                }
                if role == "AXOutline" {
                    return (nil, node, nil)
                }
                if role == "AXMenuBar" || role == "AXToolbar" || role == "AXScrollBar" { continue }
                if depth < 8 {
                    for c in AXHelper.elementsAttr(node, kAXChildrenAttribute) {
                        stack.append((c, depth + 1))
                    }
                }
            }
        }
        return nil
    }

    private static func findVerticalScrollBar(in scrollAreaChildren: [AXUIElement]) -> AXUIElement? {
        for child in scrollAreaChildren where AXHelper.role(child) == "AXScrollBar" {
            let orient = AXHelper.stringAttr(child, kAXOrientationAttribute) ?? ""
            if orient == (kAXVerticalOrientationValue as String) || orient.lowercased().contains("vertical") {
                return child
            }
            if let f = AXHelper.frame(child), f.height > f.width {
                return child
            }
        }
        return nil
    }

    /// 根据滚动条滑块占轨道比例计算保守初始步进（约 0.60 屏，限制在 1.5%~10%，保证相邻两步重叠绝不跳页）
    static func computeSafeScrollStep(scrollBar: AXUIElement?, visibleCount: Int, totalCount: Int) -> Double {
        if let sb = scrollBar, let barFrame = AXHelper.frame(sb), barFrame.height > 20 {
            let kids = AXHelper.elementsAttr(sb, kAXChildrenAttribute)
            if let thumb = kids.first(where: { AXHelper.role($0) == "AXValueIndicator" }),
               let thumbFrame = AXHelper.frame(thumb), thumbFrame.height > 4 {
                let ratio = Double(thumbFrame.height / barFrame.height)
                if ratio > 0.01 && ratio < 0.98 {
                    return max(0.015, min(0.10, ratio * 0.60))
                }
            }
        }
        if totalCount > 0 && visibleCount > 0 && totalCount > visibleCount {
            let ratio = Double(visibleCount) / Double(totalCount)
            return max(0.015, min(0.10, ratio * 0.60))
        }
        return 0.05
    }

    /// 早停判定：当当前可见页后半页已完全没有蓝点（准备就绪）、进行中或红旗会话时，说明已过活跃区，立刻停止继续往下滚
    static func shouldStopScrollingDown(visibleEntries: [DeepSidebarEntry]) -> Bool {
        guard visibleEntries.count >= 4 else { return false }
        let halfStart = visibleEntries.count / 2
        let bottomHalf = visibleEntries[halfStart...]
        let hasActiveOrBlueInBottomHalf = bottomHalf.contains { e in
            e.info.isReady || e.info.isInProgress || e.info.isFlagged
        }
        return !hasActiveOrBlueInBottomHalf
    }

    static func currentScrollValue(_ scrollBar: AXUIElement?) -> Double? {
        guard let sb = scrollBar else { return nil }
        return (AXHelper.copyAttribute(sb, kAXValueAttribute) as? NSNumber)?.doubleValue
    }

    @discardableResult
    static func setScrollValue(_ scrollBar: AXUIElement?, to value: Double) -> Bool {
        guard let sb = scrollBar else { return false }
        let clamped = max(0.0, min(1.0, value))
        return AXUIElementSetAttributeValue(sb, kAXValueAttribute as CFString, NSNumber(value: clamped)) == .success
    }

    private static func extractEntriesFromRows(
        _ rows: [AXUIElement],
        scrollPosition: Double?,
        clipToFrame: CGRect? = nil,
        maxRows: Int = 120
    ) -> [DeepSidebarEntry] {
        var result: [DeepSidebarEntry] = []
        var seen = Set<String>()

        for row in rows.prefix(maxRows) {
            let rowRole = AXHelper.role(row)
            guard rowRole == "AXRow" else { continue }
            if let clip = clipToFrame, let rf = AXHelper.frame(row) {
                if !rf.intersects(clip) { continue }
            }
            let rowSelected = (AXHelper.boolAttr(row, kAXSelectedAttribute) == true)

            // 展开 AXRow -> AXCell -> AXButton(sidebar.conversation.*)
            var q: [(AXUIElement, Int)] = [(row, 0)]
            var hops = 0
            while let (cur, d) = q.popLast() {
                hops += 1
                if hops > 16 { break }
                let r = AXHelper.role(cur)
                if DIRECT_BUTTON_ROLES.contains(r) {
                    let cid = AXHelper.identifier(cur)
                    if cid.hasPrefix("sidebar.conversation."), !seen.contains(cid) {
                        let desc = AXHelper.desc(cur)
                        let title = AXHelper.title(cur)
                        if let parsed = AXHelper.parseSidebarConversation(identifier: cid, description: desc, title: title) {
                            seen.insert(cid)
                            let rawDescLow = desc.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            let isSel = rowSelected ||
                                rawDescLow.hasPrefix("selected:") ||
                                rawDescLow.hasPrefix("已选中") ||
                                rawDescLow.hasPrefix("已选择")
                            let info = SidebarConversationInfo(
                                id: cid,
                                title: parsed.title,
                                isFlagged: parsed.isFlagged,
                                isError: parsed.isError,
                                isSelected: isSel,
                                isInProgress: parsed.isInProgress,
                                isReady: parsed.isReady
                            )
                            result.append(DeepSidebarEntry(info: info, element: cur, scrollPosition: scrollPosition))
                        }
                    }
                    continue
                }
                if d < 4 {
                    for ch in AXHelper.elementsAttr(cur, kAXChildrenAttribute).prefix(8) {
                        q.append((ch, d + 1))
                    }
                }
            }
        }
        return result
    }

    /// 直接读取 AXOutline 的完整 AXChildren（包含滚出可视区的已物化会话行）
    static func readOutlineEntries(
        outline: AXUIElement,
        scrollPosition: Double?,
        maxRows: Int = 120
    ) -> [DeepSidebarEntry] {
        let rows = AXHelper.elementsAttr(outline, kAXChildrenAttribute)
        return extractEntriesFromRows(rows, scrollPosition: scrollPosition, clipToFrame: nil, maxRows: maxRows)
    }

    /// 仅读取当前侧边栏可视视口内的会话行（自上而下顺序，用于判断当前页后半页是否还有蓝点）
    static func readVisibleOutlineEntries(
        outline: AXUIElement,
        scrollAreaFrame: CGRect?,
        scrollPosition: Double?
    ) -> [DeepSidebarEntry] {
        let visRows = AXHelper.elementsAttr(outline, kAXVisibleRowsAttribute)
        if !visRows.isEmpty {
            let entries = extractEntriesFromRows(visRows, scrollPosition: scrollPosition, clipToFrame: scrollAreaFrame, maxRows: 40)
            if !entries.isEmpty { return entries }
        }
        let allRows = AXHelper.elementsAttr(outline, kAXChildrenAttribute)
        return extractEntriesFromRows(allRows, scrollPosition: scrollPosition, clipToFrame: scrollAreaFrame, maxRows: 120)
    }

    /// 采集侧边栏会话列表：
    /// - allowScroll=false：优先在最顶部 (0.0) 读取已物化会话（若 ensureStartAtTop=true 且当前滚动条不在顶部，先归顶到 0.0 再从上往下看）
    /// - allowScroll=true：严格从最顶部 (0.0) 起按约 0.6 屏重叠步进逐段下滚，绝不跳页；一旦当前页后半页已无蓝点/进行中/红旗即刻早停并恢复原滚动位置
    static func collectAllEntries(
        in windows: [AXUIElement],
        fallbackEntries: [(info: SidebarConversationInfo, element: AXUIElement)],
        allowScroll: Bool,
        ensureStartAtTop: Bool = false,
        isCancelled: () -> Bool,
        isUserInteracting: () -> Bool
    ) -> (entries: [DeepSidebarEntry], scrollBar: AXUIElement?, originalScrollPos: Double?, stoppedEarlyAt: Double?) {
        guard let containers = findSidebarContainers(in: windows) else {
            let wrapped = fallbackEntries.map { DeepSidebarEntry(info: $0.info, element: $0.element, scrollPosition: nil) }
            return (wrapped, nil, nil, nil)
        }

        let outline = containers.outline
        let scrollBar = containers.scrollBar
        let scrollAreaFrame = containers.scrollArea.flatMap { AXHelper.frame($0) }
        let origPos = currentScrollValue(scrollBar)

        var merged: [DeepSidebarEntry] = []
        var indexById: [String: Int] = [:]

        @discardableResult
        func merge(_ batch: [DeepSidebarEntry]) -> Int {
            var added = 0
            for item in batch {
                if let existingIdx = indexById[item.info.id] {
                    merged[existingIdx] = item
                } else {
                    indexById[item.info.id] = merged.count
                    merged.append(item)
                    added += 1
                }
            }
            return added
        }

        if !allowScroll {
            var effectivePos = origPos
            if ensureStartAtTop, let sb = scrollBar, let startPos = origPos, startPos > 0.02,
               !isCancelled(), !isUserInteracting() {
                if setScrollValue(sb, to: 0.0) {
                    usleep(150_000)
                    effectivePos = 0.0
                }
            }
            // 先按最顶部可视区与 AXOutline 自上而下读取，确保顶部最新会话始终排最前
            let vis = readVisibleOutlineEntries(outline: outline, scrollAreaFrame: scrollAreaFrame, scrollPosition: effectivePos)
            merge(vis)
            merge(readOutlineEntries(outline: outline, scrollPosition: effectivePos))
            if effectivePos == origPos {
                merge(fallbackEntries.map { DeepSidebarEntry(info: $0.info, element: $0.element, scrollPosition: effectivePos) })
            }
            return (merged, scrollBar, origPos, nil)
        }

        // allowScroll=true：严格从顶部 (0.0) 开始，逐半屏/0.7屏温和下探，绝不跳页、绝不盲拉到底
        var stoppedEarlyAt: Double? = nil
        if let sb = scrollBar, let startPos = origPos {
            var didScroll = false
            var pos = 0.0
            if startPos > 0.02 {
                if setScrollValue(sb, to: 0.0) {
                    didScroll = true
                    usleep(150_000)
                }
            }

            let topVisible = readVisibleOutlineEntries(outline: outline, scrollAreaFrame: scrollAreaFrame, scrollPosition: 0.0)
            let topAll = readOutlineEntries(outline: outline, scrollPosition: 0.0)
            merge(topVisible)
            merge(topAll)

            var step = computeSafeScrollStep(scrollBar: sb, visibleCount: topVisible.count, totalCount: topAll.count)
            var prevVisibleIds = Set(topVisible.map { $0.info.id })
            var staleSteps = 0

            if shouldStopScrollingDown(visibleEntries: topVisible) {
                stoppedEarlyAt = 0.0
            } else {
                var stepIndex = 0
                while pos < 0.99 && stepIndex < 18 {
                    if isCancelled() || isUserInteracting() { break }
                    stepIndex += 1
                    let candidatePos = min(1.0, pos + step)
                    guard setScrollValue(sb, to: candidatePos) else { break }
                    didScroll = true
                    usleep(140_000)
                    if isCancelled() || isUserInteracting() { break }

                    let vis = readVisibleOutlineEntries(outline: outline, scrollAreaFrame: scrollAreaFrame, scrollPosition: candidatePos)
                    let curVisIds = Set(vis.map { $0.info.id })

                    // 自适应重叠校验：若本步与上一页 0 重叠（说明超长列表导致一步滚过了超过 1 页），立刻将步进减半回退重采，数学上保证绝不跳过任何一行！
                    if !prevVisibleIds.isEmpty && !curVisIds.isEmpty && prevVisibleIds.isDisjoint(with: curVisIds) && step > 0.008 {
                        step = max(0.008, step * 0.5)
                        continue
                    }

                    pos = candidatePos
                    let movedView = (curVisIds != prevVisibleIds)
                    prevVisibleIds = curVisIds
                    _ = merge(vis)
                    _ = merge(readOutlineEntries(outline: outline, scrollPosition: pos))
                    if !movedView {
                        staleSteps += 1
                    } else {
                        staleSteps = 0
                    }

                    if shouldStopScrollingDown(visibleEntries: vis) {
                        stoppedEarlyAt = pos
                        break
                    }
                    if staleSteps >= 2 {
                        stoppedEarlyAt = pos
                        break
                    }
                }
            }

            if didScroll {
                _ = setScrollValue(sb, to: startPos)
            }
        } else {
            merge(readOutlineEntries(outline: outline, scrollPosition: origPos))
            merge(fallbackEntries.map { DeepSidebarEntry(info: $0.info, element: $0.element, scrollPosition: origPos) })
        }

        return (merged, scrollBar, origPos, stoppedEarlyAt)
    }

    /// 激活指定侧边栏会话：若因滚出视口导致首次 AXPress 失败，自动滚至对应位置刷新句柄后再点
    static func activateEntry(
        _ entry: DeepSidebarEntry,
        scrollBar: AXUIElement?,
        windowsProvider: @escaping () -> [AXUIElement],
        findLiveSidebarButton: (String, String) -> AXUIElement?
    ) -> Bool {
        let winTitleProvider: () -> [String] = {
            windowsProvider().map { AXHelper.normalizeText(AXHelper.title($0)) }
        }
        if AXHelper.activateSidebarItem(entry.element, expectedTitle: entry.info.title, windowTitlesProvider: winTitleProvider) == .success {
            return true
        }
        if let sb = scrollBar, let pos = entry.scrollPosition {
            _ = setScrollValue(sb, to: pos)
            usleep(160_000)
            let liveWins = windowsProvider()
            if let containers = findSidebarContainers(in: liveWins) {
                let fresh = readOutlineEntries(outline: containers.outline, scrollPosition: pos)
                if let hit = fresh.first(where: { $0.info.id == entry.info.id }),
                   AXHelper.activateSidebarItem(hit.element, expectedTitle: entry.info.title, windowTitlesProvider: winTitleProvider) == .success {
                    return true
                }
            }
        }
        if let liveBtn = findLiveSidebarButton(entry.info.id, entry.info.title.lowercased()),
           AXHelper.activateSidebarItem(liveBtn, expectedTitle: entry.info.title, windowTitlesProvider: winTitleProvider) == .success {
            return true
        }
        return false
    }
}

// ============================================================================
// MARK: - 第二级：Gemini 后台对话正文读取与安全续发器（零剪贴板 / 零抢焦点）
// ============================================================================

struct GeminiChatTurnSnapshot {
    let isStreaming: Bool
    let composerTextArea: AXUIElement?
    let composerDraftEmpty: Bool
    let sendButton: AXUIElement?
    let lastUserMessage: String
    let lastAssistantReply: String
    let errorBanner: String?
}

enum SwarmChatInspector {
    /// 从当前打开的 Gemini 窗口中提取：是否在生成、输入框句柄、最后一条用户消息、最后一条 AI 回复和报错横幅
    static func inspectActiveChat(in windows: [AXUIElement]) -> GeminiChatTurnSnapshot {
        var isStreaming = false
        var composerTextArea: AXUIElement? = nil
        var composerDraftEmpty = true
        var sendButton: AXUIElement? = nil
        var errorBanner: String? = nil
        var messageRows: [AXUIElement] = []

        let deadline = Date().addingTimeInterval(3.8)
        let prunedRoles: Set<String> = ["AXOutline", "AXScrollBar", "AXMenuBar", "AXToolbar", "AXSplitter", "AXColumn"]

        for win in windows {
            if Date() >= deadline { break }
            var stack: [(AXUIElement, Int)] = [(win, 0)]
            var visited = 0
            while let (node, depth) = stack.popLast() {
                visited += 1
                if visited > 1100 || (visited % 32 == 0 && Date() >= deadline) { break }
                let role = AXHelper.role(node)
                let id = AXHelper.identifier(node)

                if prunedRoles.contains(role) { continue }

                if role == "AXButton" {
                    if id == "stop_button" {
                        isStreaming = true
                    } else if id == "send_button" {
                        sendButton = node
                    }
                    continue
                }

                if role == "AXRow" && AXHelper.subrole(node) == "AXTableRow" {
                    messageRows.append(node)
                    continue
                }

                if role == "AXTextArea" && composerTextArea == nil {
                    var settable: DarwinBoolean = false
                    AXUIElementIsAttributeSettable(node, kAXValueAttribute as CFString, &settable)
                    let desc = AXHelper.desc(node).trimmingCharacters(in: .whitespacesAndNewlines)
                    let help = AXHelper.help(node).trimmingCharacters(in: .whitespacesAndNewlines)
                    // 仅匹配底部输入区 AXTextArea（可写 + 含提示文案），绝不误命中消息气泡里的只读 AXTextArea
                    if settable.boolValue && (!desc.isEmpty || !help.isEmpty) {
                        composerTextArea = node
                        let cur = AXHelper.valueText(node).trimmingCharacters(in: .whitespacesAndNewlines)
                        composerDraftEmpty = cur.isEmpty
                    }
                    continue
                }

                // 仅在 AXStaticText 上读取 AXValue，避免在数百个 AXGroup 容器上触发昂贵的跨进程 AXValue IPC
                if role == "AXStaticText" && errorBanner == nil {
                    let val = AXHelper.valueText(node)
                    let desc = val.isEmpty ? AXHelper.desc(node) : ""
                    let candidate = !val.isEmpty ? val : desc
                    if !candidate.isEmpty && AXHelper.isChatErrorBanner(candidate) {
                        errorBanner = AXHelper.normalizeText(candidate, maxLength: 140)
                    }
                }

                if depth < 16 {
                    let kids = AXHelper.elementsAttr(node, kAXChildrenAttribute)
                    for child in kids.suffix(24) {
                        stack.append((child, depth + 1))
                    }
                }
            }
            if composerTextArea != nil || !messageRows.isEmpty { break }
        }

        // messageRows 按自底向上顺序收集（因为 suffix + popLast 优先遍历底部元素）
        // 收集最近一轮 AI 回复（直到遇到最近一条用户消息即停止，避免串入上一轮旧回复）
        var assistantSegments: [String] = []
        var lastUserMessage = ""

        for row in messageRows.prefix(8) {
            if Date() >= deadline { break }
            let extracted = extractRowContent(row, deadline: deadline)
            if extracted.isDisclaimer || extracted.text.isEmpty { continue }
            if extracted.isUserMessage {
                lastUserMessage = extracted.text
                break
            } else {
                if assistantSegments.count < 3 {
                    assistantSegments.append(extracted.text)
                }
            }
        }
        let lastAssistantReply = assistantSegments.reversed().joined(separator: "\n")

        return GeminiChatTurnSnapshot(
            isStreaming: isStreaming,
            composerTextArea: composerTextArea,
            composerDraftEmpty: composerDraftEmpty,
            sendButton: sendButton,
            lastUserMessage: String(lastUserMessage.suffix(600)),
            lastAssistantReply: String(lastAssistantReply.suffix(2000)),
            errorBanner: errorBanner
        )
    }

    private static func extractRowContent(_ row: AXUIElement, deadline: Date = Date().addingTimeInterval(2.0)) -> (text: String, isUserMessage: Bool, isAssistantMessage: Bool, isDisclaimer: Bool) {
        var chunks: [String] = []
        var isUser = false
        var isAssistant = false
        var isDisclaimer = false

        var stack: [(AXUIElement, Int)] = [(row, 0)]
        var visited = 0
        while let (node, depth) = stack.popLast() {
            visited += 1
            if visited > 140 || (visited % 24 == 0 && Date() >= deadline) { break }
            let role = AXHelper.role(node)
            let id = AXHelper.identifier(node)

            if id == "copy-button" || id.hasPrefix("thumb-up") || id.hasPrefix("thumb-down") {
                isAssistant = true
                continue
            }

            let isUserMarker = id.contains("userMessage") || id.contains("tab_stop_取消-tab_stop_更新") || id.contains("tab_stop_Cancel")
            if isUserMarker || role == "AXTextArea" || role == "AXStaticText" {
                let val = AXHelper.valueText(node).trimmingCharacters(in: .whitespacesAndNewlines)
                let desc = val.isEmpty ? AXHelper.desc(node).trimmingCharacters(in: .whitespacesAndNewlines) : ""
                if desc.contains("Gemini 是一款 AI 工具") || desc.lowercased().contains("gemini is an ai tool") || val.contains("Gemini 是一款 AI 工具") {
                    isDisclaimer = true
                    return ("", false, false, true)
                }
                let txt = !val.isEmpty ? val : desc
                if isUserMarker {
                    isUser = true
                    if !txt.isEmpty { chunks.append(txt) }
                    continue
                }
                if txt.count >= 2 && txt != "已收起" && txt != "已完成" && txt != "Collapsed" {
                    chunks.append(txt)
                }
            }

            if depth < 12 {
                let kids = AXHelper.elementsAttr(node, kAXChildrenAttribute)
                for c in kids.prefix(28).reversed() {
                    stack.append((c, depth + 1))
                }
            }
        }

        // 去重拼接文本片段
        var dedup: [String] = []
        var seen = Set<String>()
        for c in chunks {
            let clean = c.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, !seen.contains(clean) else { continue }
            seen.insert(clean)
            dedup.append(clean)
        }
        return (dedup.joined(separator: "\n"), isUser, isAssistant, isDisclaimer)
    }

    /// 零焦点后台发送续跑文本：写入 AXValue -> 等待 send_button 启用 -> AXPress 点击发送
    static func sendBackgroundReply(
        text: String,
        in windows: [AXUIElement],
        dryRun: Bool
    ) -> (sent: Bool, note: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return (false, "回复文本为空") }

        let snap = inspectActiveChat(in: windows)
        if snap.isStreaming {
            return (false, "会话已恢复运行（检测到 stop_button），跳过发送")
        }
        guard let ta = snap.composerTextArea else {
            return (false, "未找到底部输入区 AXTextArea")
        }
        guard snap.composerDraftEmpty else {
            return (false, "输入框存在未发送草稿，已跳过避免覆盖用户输入")
        }
        if dryRun {
            return (true, "[DRY-RUN] 模拟发送「\(clean)」")
        }

        let setErr = AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, clean as CFTypeRef)
        guard setErr == .success else {
            return (false, "写入输入区 AXValue 失败 (AXError=\(setErr.rawValue))")
        }

        // 等待原生 send_button 出现并启用（最多 1.2s）
        let deadline = Date().addingTimeInterval(1.2)
        var readySendBtn: AXUIElement? = nil
        while Date() < deadline {
            usleep(80_000)
            let cur = inspectActiveChat(in: windows)
            if let sb = cur.sendButton, AXHelper.boolAttr(sb, kAXEnabledAttribute) == true {
                readySendBtn = sb
                break
            }
        }
        guard let sendBtn = readySendBtn else {
            // 回滚清空测试写入的文本，不留脏草稿
            _ = AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, "" as CFTypeRef)
            return (false, "写入后未发现可用的原生 send_button，已清空草稿")
        }

        let pressErr = AXUIElementPerformAction(sendBtn, kAXPressAction as CFString)
        guard pressErr == .success else {
            _ = AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, "" as CFTypeRef)
            return (false, "点击 send_button 失败 (AXError=\(pressErr.rawValue))")
        }

        // 验证发送生效（输入区清空或 stop_button 出现，最多等 1.6s）
        let verifyDeadline = Date().addingTimeInterval(1.6)
        while Date() < verifyDeadline {
            usleep(100_000)
            let cur = inspectActiveChat(in: windows)
            if cur.isStreaming || cur.composerDraftEmpty {
                return (true, "已后台发送「\(clean)」")
            }
        }
        return (false, "点击发送后 1.6s 内未确认发出")
    }
}

// ============================================================================
// MARK: - 第三级：规则 + 可选外部中转站 AI 判别器（Fail-Closed）
// ============================================================================

enum SwarmResumeAction: String {
    case `continue` = "continue"
    case waitHuman = "wait_human"
    case done = "done"
}

struct SwarmJudgeVerdict {
    let action: SwarmResumeAction
    let reply: String
    let reason: String
    let source: String // "hard_guard" | "rules" | "llm"
}

enum SwarmResumeJudge {
    /// 绝对安全前置拦截（无任务依赖版本，供 Swarm 续跑、空闲唤醒与普通蓝点会话共用，Fail-Closed）
    static func hardPreFilterSnapshot(
        _ snapshot: GeminiChatTurnSnapshot
    ) -> SwarmJudgeVerdict? {
        let combinedLow = (snapshot.lastAssistantReply + "\n" + (snapshot.errorBanner ?? "")).lowercased()

        // 0) 单会话上下文触发工具防注入安全分类器误判拦截（3p_tool_sybill_policy / POLICY_DECISION_DENY，非账号风控）-> 标记拉黑该旧会话，不再继续在该会话发消息
        let isPolicyPoisoned =
            combinedLow.contains("3p_tool_sybill_policy") ||
            combinedLow.contains("policy_decision_deny") ||
            (combinedLow.contains("sybill") && combinedLow.contains("deny")) ||
            (combinedLow.contains("永久拦截") && (combinedLow.contains("run_command") || combinedLow.contains("client:"))) ||
            combinedLow.contains("在当前会话内无法继续执行本地") ||
            combinedLow.contains("新建一个空白会话")
        if isPolicyPoisoned {
            return SwarmJudgeVerdict(
                action: .waitHuman,
                reply: "",
                reason: "会话触发工具安全策略误判拦截 (POLICY_DECISION_DENY，单会话上下文受污染，非账号风控)，已标记拉黑旧会话，请换干净新窗继续",
                source: "poisoned_guard"
            )
        }

        // 1) 用量限额耗尽 -> 绝不继续烧请求
        let quotaSignals = [
            "reached your current usage limit", "reached your usage limit",
            "too many requests", "已达到当前用量限额", "用量已达上限", "提交的请求数量过多"
        ]
        if quotaSignals.contains(where: { combinedLow.contains($0) }) {
            return SwarmJudgeVerdict(
                action: .waitHuman,
                reply: "",
                reason: "检测到额度或限流提示，暂停自动续跑",
                source: "hard_guard"
            )
        }

        // 2) 安全红线 / 审批权限弹窗要求人工确认
        let securitySignals = [
            "辅助功能权限", "完全磁盘访问", "管理员密码", "请手动授权",
            "需要人类审批", "高危操作待确认", "系统设置"
        ]
        if securitySignals.contains(where: { combinedLow.contains($0) }) {
            return SwarmJudgeVerdict(
                action: .waitHuman,
                reply: "",
                reason: "回复涉及系统权限/高危审批，交由人工处理",
                source: "hard_guard"
            )
        }
        return nil
    }

    /// 绝对安全前置拦截（无论是否开启外部 LLM 都优先执行，Fail-Closed）
    static func hardPreFilter(
        task: SwarmInProgressTask,
        snapshot: GeminiChatTurnSnapshot
    ) -> SwarmJudgeVerdict? {
        return hardPreFilterSnapshot(snapshot)
    }

    /// 本地零成本规则分类（不依赖外部 API 时使用，或作为明确断流/步数上限的兜底）
    static func evaluateByRules(
        task: SwarmInProgressTask,
        snapshot: GeminiChatTurnSnapshot,
        defaultReply: String
    ) -> SwarmJudgeVerdict {
        if let hard = hardPreFilter(task: task, snapshot: snapshot) {
            return hard
        }

        let userLow = snapshot.lastUserMessage.lowercased()
        // 如果最后一条用户消息明显不是 Swarm 任务指令或续跑口令，说明用户在窗口里聊了别的话题（如排查键盘），保守交给人工
        if !userLow.isEmpty {
            let swarmOrResumeHints = [
                task.assignee.lowercased(), "swarm", "swarmctl", "gbatch",
                "继续", "continue", "resume", "proceed", "下一步", "接着", "go on", "keep going"
            ]
            if userLow.count > 12 && !swarmOrResumeHints.contains(where: { userLow.contains($0) }) {
                return SwarmJudgeVerdict(
                    action: .waitHuman,
                    reply: "",
                    reason: "最后一条用户消息疑似非 Swarm 对话，保守交由人工确认",
                    source: "rules"
                )
            }
        }

        let replyLow = snapshot.lastAssistantReply.lowercased()
        let bannerLow = (snapshot.errorBanner ?? "").lowercased()

        // 高置信度可续跑信号（RPC/工具流断连、步数上限、显式提示回复继续、网络错误横幅）
        let transientSignals = [
            "remote_tool_device_unreachable",
            "client stream disconnected",
            "stream disconnected",
            "deadline_exceeded",
            "code=14",
            "rpc 超时", "rpc timeout",
            "客户端工具流", "执行通道", "连接已中断", "网络连接已中断", "连接中断",
            "120 步", "步数上限", "单轮模型调用步数上限", "单回合上限", "step limit", "turn limit", "max steps",
            "回复「继续」", "回复\"继续\"", "回复 继续", "发送继续", "发一句继续", "reply \"continue\"", "reply continue",
            "请回复继续", "恢复连接后", "待本机客户端工具流恢复"
        ]
        let hitTransient = transientSignals.contains(where: { replyLow.contains($0) }) || !bannerLow.isEmpty

        // 需要人类做设计/冲突决策的负面信号
        let humanDecisionSignals = [
            "请确认方案", "请选择以下", "请人类决策", "等待人类决策", "等待你的决定", "需要你确认",
            "无法安全合并", "实质冲突", "请决定", "选方案 a", "选方案 b", "which option", "please choose",
            "need your decision", "cannot proceed without your", "请提供 api key", "缺少凭证"
        ]
        let hitHumanDecision = humanDecisionSignals.contains(where: { replyLow.contains($0) })

        if hitHumanDecision && !hitTransient {
            return SwarmJudgeVerdict(
                action: .waitHuman,
                reply: "",
                reason: "AI 回复在等待人工决策或确认，已转人工",
                source: "rules"
            )
        }

        if hitTransient {
            return SwarmJudgeVerdict(
                action: .continue,
                reply: defaultReply,
                reason: !bannerLow.isEmpty
                    ? "命中页面网络中断横幅且看板任务 #\(task.taskId) 仍为 in_progress"
                    : "命中工具断连/步数上限特征且看板任务 #\(task.taskId) 仍为 in_progress",
                source: "rules"
            )
        }

        // 未命中明确瞬断特征，但看板任务仍在 in_progress 且回复带有明确的「唯一 P0 下一步 / 尚未执行 swarmctl done」未完结迹象
        let unfinishedHints = [
            "唯一 p0 下一步", "下一步将", "尚未执行 swarmctl done", "待验证后执行 swarmctl done",
            "已暂停", "待续跑"
        ]
        if unfinishedHints.contains(where: { replyLow.contains($0) }) && !hitHumanDecision {
            return SwarmJudgeVerdict(
                action: .continue,
                reply: defaultReply,
                reason: "看板任务 #\(task.taskId) 仍为 in_progress 且回复含未完结下一步",
                source: "rules"
            )
        }

        return SwarmJudgeVerdict(
            action: .waitHuman,
            reply: "",
            reason: "未命中明确自动续跑特征（可启用中转站 AI 判别或手动查看）",
            source: "rules"
        )
    }

    /// 异步调用用户配置的 OpenAI 兼容中转站小模型做二审判断
    static func evaluateWithRelayLLM(
        cfg: SwarmAutoResumeConfig,
        task: SwarmInProgressTask,
        snapshot: GeminiChatTurnSnapshot,
        completion: @escaping (SwarmJudgeVerdict) -> Void
    ) {
        if let hard = hardPreFilter(task: task, snapshot: snapshot) {
            completion(hard)
            return
        }
        guard let url = cfg.resolvedChatCompletionsURL, cfg.isLLMConfigured else {
            completion(evaluateByRules(task: task, snapshot: snapshot, defaultReply: cfg.replyText))
            return
        }

        let sysPrompt = """
你是 Swarm 多智能体本地任务守护判别器。请根据任务状态、最后一条用户消息与 AI 最后一条回复，严格输出单行 JSON（不要输出任何 Markdown 代码块或多余文字）：
{"action":"continue"|"wait_human"|"done","reply":"继续","reason":"20字以内中文原因"}

判定铁律：
1. 若 AI 因网络/RPC 断流（如 REMOTE_TOOL_DEVICE_UNREACHABLE、Client stream disconnected、超时）、单轮步数上限（如 120 步）或未完结中断，且看板任务仍为 in_progress -> 返回 "continue"，reply 填 "继续"（简短无害续跑词）。
2. 若 AI 在向人类提问需求/方案选择/代码冲突裁决/缺权限或密钥，或最后一条用户消息明显在聊与该 Swarm 任务无关的私人话题 -> 必须返回 "wait_human"。
3. 若 AI 明确表示已完成并已提交 swarmctl done、或任务已按 Stop-on-Idle 正常休眠结束 -> 返回 "done"。
4. 拿不准时一律返回 "wait_human"（宁可提醒人类，绝不盲发）。
"""
        let userContent = """
Swarm 看板: \(task.swarmName)
Worker 名称: \(task.assignee)
看板中仍处于 in_progress 的任务: #\(task.taskId) \(task.taskTitle)
页面错误横幅: \(snapshot.errorBanner ?? "无")
最后一条用户消息(截断):
\(snapshot.lastUserMessage.isEmpty ? "(空)" : snapshot.lastUserMessage)

最后一条 AI 回复(末尾截断):
\(snapshot.lastAssistantReply.isEmpty ? "(未提取到正文)" : snapshot.lastAssistantReply)
"""

        let bodyObj = buildChatRequestBody(
            cfg: cfg,
            messages: [
                ["role": "system", "content": sysPrompt],
                ["role": "user", "content": userContent]
            ],
            baseMaxTokens: 220
        )

        guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj) else {
            completion(evaluateByRules(task: task, snapshot: snapshot, defaultReply: cfg.replyText))
            return
        }

        var req = URLRequest(url: url, timeoutInterval: cfg.llmTimeoutSec)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(cfg.llmApiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = bodyData

        let taskReq = URLSession.shared.dataTask(with: req) { data, response, error in
            if let error = error {
                Logger.log("SWARM-LLM", "中转站调用失败: \(error.localizedDescription)，回退保守规则")
                let fallback = evaluateByRules(task: task, snapshot: snapshot, defaultReply: cfg.replyText)
                completion(fallback)
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status), let data = data else {
                let errPreview = data.flatMap { String(data: $0, encoding: .utf8) }?.prefix(140) ?? ""
                Logger.log("SWARM-LLM", "中转站 HTTP \(status): \(errPreview)，回退保守规则")
                completion(evaluateByRules(task: task, snapshot: snapshot, defaultReply: cfg.replyText))
                return
            }

            if let verdict = parseOpenAIResponse(data: data, defaultReply: cfg.replyText) {
                completion(verdict)
            } else {
                Logger.log("SWARM-LLM", "中转站返回无法解析为合法 JSON，回退保守规则")
                completion(evaluateByRules(task: task, snapshot: snapshot, defaultReply: cfg.replyText))
            }
        }
        taskReq.resume()
    }

    /// 构造 OpenAI 兼容请求体：自动适配 reasoning_effort、思维链 token 预算与严格推理模型的 temperature 限制
    static func buildChatRequestBody(
        cfg: SwarmAutoResumeConfig,
        messages: [[String: String]],
        baseMaxTokens: Int
    ) -> [String: Any] {
        let modelLow = cfg.llmModel.lowercased()
        let effort = cfg.llmReasoningEffort

        let isStrictOpenAIReasoning =
            modelLow.hasPrefix("o1") || modelLow.contains("/o1") ||
            modelLow.hasPrefix("o3") || modelLow.contains("/o3") ||
            modelLow.hasPrefix("o4") || modelLow.contains("/o4") ||
            modelLow.hasPrefix("gpt-5") || modelLow.contains("/gpt-5")

        let looksLikeThinkingModel =
            isStrictOpenAIReasoning ||
            modelLow.contains("gemini-2.5") ||
            modelLow.contains("gemini-3") ||
            modelLow.contains("reasoner") ||
            modelLow.contains("thinking") ||
            modelLow.contains("-r1") ||
            modelLow.contains("qwq")

        let effectiveMaxTokens: Int
        switch effort {
        case "high", "xhigh":
            effectiveMaxTokens = max(baseMaxTokens, 2400)
        case "medium":
            effectiveMaxTokens = max(baseMaxTokens, 1600)
        case "low", "minimal":
            effectiveMaxTokens = max(baseMaxTokens, 900)
        case "none":
            effectiveMaxTokens = baseMaxTokens
        default:
            effectiveMaxTokens = looksLikeThinkingModel ? max(baseMaxTokens, 900) : baseMaxTokens
        }

        var body: [String: Any] = [
            "model": cfg.llmModel,
            "max_tokens": effectiveMaxTokens,
            "messages": messages
        ]
        if !isStrictOpenAIReasoning {
            body["temperature"] = 0.0
        }
        if !effort.isEmpty {
            body["reasoning_effort"] = effort
        }
        return body
    }

    private static func extractMessageText(from msg: [String: Any]) -> String? {
        if let str = msg["content"] as? String {
            return str
        }
        if let parts = msg["content"] as? [[String: Any]] {
            let texts = parts.compactMap { part -> String? in
                if let t = part["type"] as? String, t != "text" && t != "output_text" { return nil }
                return part["text"] as? String
            }
            if !texts.isEmpty {
                return texts.joined(separator: "\n")
            }
        }
        return nil
    }

    private static func stripThinkBlocks(_ raw: String) -> String {
        return raw.replacingOccurrences(
            of: #"(?is)<think>.*?</think>"#,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseVerdictJSONObject(_ text: String) -> [String: Any]? {
        // 优先尝试最外层 {...}，若存在前后多组大括号则回退尝试最后一组 {...}
        if let s = text.firstIndex(of: "{"), let e = text.lastIndex(of: "}"), s <= e {
            let slice = String(text[s...e])
            if let d = slice.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               obj["action"] != nil {
                return obj
            }
        }
        // 从后向前查找最后一个合法 JSON 对象
        let chars = Array(text)
        var depth = 0
        var endPos: Int? = nil
        for i in stride(from: chars.count - 1, through: 0, by: -1) {
            let ch = chars[i]
            if ch == "}" {
                if depth == 0 { endPos = i }
                depth += 1
            } else if ch == "{" {
                depth -= 1
                if depth == 0, let ep = endPos {
                    let slice = String(chars[i...ep])
                    if let d = slice.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                       obj["action"] != nil {
                        return obj
                    }
                    endPos = nil
                } else if depth < 0 {
                    depth = 0
                    endPos = nil
                }
            }
        }
        return nil
    }

    static func parseOpenAIResponse(data: Data, defaultReply: String) -> SwarmJudgeVerdict? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let msg = choices.first?["message"] as? [String: Any],
              let rawContent = extractMessageText(from: msg) else {
            return nil
        }

        // 剥离推理模型可能内嵌的 <think>...</think> 思维链块，再提取合法 JSON 对象
        let cleaned = stripThinkBlocks(rawContent)
        guard let parsed = parseVerdictJSONObject(cleaned),
              let actionStr = (parsed["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              let action = SwarmResumeAction(rawValue: actionStr) else {
            return nil
        }
        let reason = ((parsed["reason"] as? String) ?? "中转站 AI 判定").trimmingCharacters(in: .whitespacesAndNewlines)
        var reply = ((parsed["reply"] as? String) ?? defaultReply).trimmingCharacters(in: .whitespacesAndNewlines)
        // 安全约束：续跑词限制短文本且拦截任何命令/换行注入，防止外部模型或页面内容诱导发送异常指令
        let replyLow = reply.lowercased()
        let forbiddenReplyTokens = ["\n", "\r", ";", "&&", "||", "`", "$(", "rm ", "sudo ", "git ", "curl ", "wget ", "chmod ", "chown ", "kill "]
        if reply.isEmpty || reply.count > 30 || forbiddenReplyTokens.contains(where: { replyLow.contains($0) }) {
            reply = defaultReply
        }
        return SwarmJudgeVerdict(action: action, reply: reply, reason: reason, source: "llm")
    }

    /// 方案 B：非 Swarm 普通蓝点会话的极严格本地规则判别（仅明确 RPC 断流/步数上限/错误横幅才续跑，其余一律 done，绝不误打扰正常问答）
    static func evaluateGeneralBlueDotByRules(
        title: String,
        snapshot: GeminiChatTurnSnapshot,
        defaultReply: String
    ) -> SwarmJudgeVerdict {
        if let hard = hardPreFilterSnapshot(snapshot) {
            return hard
        }
        let replyLow = snapshot.lastAssistantReply.lowercased()
        let bannerLow = (snapshot.errorBanner ?? "").lowercased()

        let strictTransientSignals = [
            "remote_tool_device_unreachable",
            "client stream disconnected",
            "stream disconnected",
            "deadline_exceeded",
            "rpc 超时", "rpc timeout",
            "120 步", "步数上限", "单轮模型调用步数上限", "单回合上限", "step limit", "turn limit", "max steps",
            "回复「继续」", "回复\"继续\"", "回复 继续", "发送继续", "发一句继续", "请回复继续",
            "reply \"continue\"", "reply continue", "待本机客户端工具流恢复"
        ]
        if !bannerLow.isEmpty || strictTransientSignals.contains(where: { replyLow.contains($0) }) {
            return SwarmJudgeVerdict(
                action: .continue,
                reply: defaultReply,
                reason: !bannerLow.isEmpty
                    ? "蓝点会话命中网络错误横幅"
                    : "蓝点会话命中明确 RPC 断流或步数上限特征",
                source: "rules"
            )
        }
        return SwarmJudgeVerdict(
            action: .done,
            reply: "",
            reason: "普通蓝点会话未命中明确异常中断特征，按已完成跳过",
            source: "rules"
        )
    }

    /// 方案 B：非 Swarm 普通蓝点会话的中转站 AI 判别（严格区分“真完成/正常回复”与“多步任务中途被 RPC/步数上限打断”）
    static func evaluateGeneralBlueDotWithRelayLLM(
        cfg: SwarmAutoResumeConfig,
        title: String,
        snapshot: GeminiChatTurnSnapshot,
        completion: @escaping (SwarmJudgeVerdict) -> Void
    ) {
        if let hard = hardPreFilterSnapshot(snapshot) {
            completion(hard)
            return
        }
        guard let url = cfg.resolvedChatCompletionsURL, cfg.isLLMConfigured else {
            completion(evaluateGeneralBlueDotByRules(title: title, snapshot: snapshot, defaultReply: cfg.replyText))
            return
        }

        let sysPrompt = """
你是 Gemini 桌面端「普通蓝点会话」异常中断判别器。请注意：这**不是** Swarm 看板任务，很可能是普通已完成对话或单聊长开发任务。请严格输出单行 JSON（禁止输出任何 Markdown 代码块或多余文字）：
{"action":"continue"|"wait_human"|"done","reply":"继续","reason":"20字以内中文原因"}

判定铁律（宁可判 done，绝不对正常聊完的对话乱发继续）：
1. 只有当 AI 明显是在执行多步编码/排障/Agent 任务途中，因 RPC/工具流断连（如 REMOTE_TOOL_DEVICE_UNREACHABLE、Client stream disconnected、超时）、单轮步数上限（如 120 步）、网络错误横幅或明确写出「请回复继续以完成剩余步骤」而被迫半途停下时 -> 才返回 "continue"，reply 填 "继续"。
2. 如果 AI 已经正常答完、给出了完整方案/总结/报告，或者只是礼貌问“还需要帮您做什么吗 / 如果需要我可以继续展开” -> 必须返回 "done"！
3. 如果 AI 明确卡在需要人类二选一决策、需求确认、提供密钥/权限或代码冲突裁决 -> 返回 "wait_human"。
4. 拿不准时一律返回 "done"。
"""
        let userContent = """
会话标题: \(title)
页面错误横幅: \(snapshot.errorBanner ?? "无")
最后一条用户消息(截断):
\(snapshot.lastUserMessage.isEmpty ? "(空)" : snapshot.lastUserMessage)

最后一条 AI 回复(末尾截断):
\(snapshot.lastAssistantReply.isEmpty ? "(未提取到正文)" : snapshot.lastAssistantReply)
"""
        let bodyObj = buildChatRequestBody(
            cfg: cfg,
            messages: [
                ["role": "system", "content": sysPrompt],
                ["role": "user", "content": userContent]
            ],
            baseMaxTokens: 220
        )
        guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj) else {
            completion(evaluateGeneralBlueDotByRules(title: title, snapshot: snapshot, defaultReply: cfg.replyText))
            return
        }

        var req = URLRequest(url: url, timeoutInterval: cfg.llmTimeoutSec)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(cfg.llmApiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = bodyData

        URLSession.shared.dataTask(with: req) { data, response, error in
            if let error = error {
                Logger.log("SWARM-BLUEDOT-LLM", "普通蓝点中转站调用失败: \(error.localizedDescription)，回退严格规则")
                completion(evaluateGeneralBlueDotByRules(title: title, snapshot: snapshot, defaultReply: cfg.replyText))
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status), let data = data,
                  let verdict = parseOpenAIResponse(data: data, defaultReply: cfg.replyText) else {
                Logger.log("SWARM-BLUEDOT-LLM", "普通蓝点中转站 HTTP \(status) 或 JSON 解析失败，回退严格规则")
                completion(evaluateGeneralBlueDotByRules(title: title, snapshot: snapshot, defaultReply: cfg.replyText))
                return
            }
            completion(verdict)
        }.resume()
    }

    /// 菜单栏一键测试中转站连通性（实测 reasoning_effort 参数是否被中转站接受）
    static func testRelayConnection(cfg: SwarmAutoResumeConfig, completion: @escaping (Bool, String) -> Void) {
        guard let url = cfg.resolvedChatCompletionsURL, cfg.isLLMConfigured else {
            completion(false, "请先填写完整的 Base URL、API Key 和 Model")
            return
        }
        let bodyObj = buildChatRequestBody(
            cfg: cfg,
            messages: [
                ["role": "user", "content": "Reply with exact JSON: {\"ok\":true}"]
            ],
            baseMaxTokens: 128
        )
        guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj) else {
            completion(false, "构造请求失败")
            return
        }
        var req = URLRequest(url: url, timeoutInterval: cfg.llmTimeoutSec)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(cfg.llmApiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = bodyData

        let start = Date()
        URLSession.shared.dataTask(with: req) { data, response, error in
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            if let error = error {
                completion(false, "网络请求失败 (\(ms)ms): \(error.localizedDescription)")
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status), let data = data else {
                let preview = data.flatMap { String(data: $0, encoding: .utf8) }?.prefix(200) ?? ""
                let lowPrev = preview.lowercased()
                if status == 400 && !cfg.llmReasoningEffort.isEmpty && (lowPrev.contains("reasoning_effort") || lowPrev.contains("reasoning")) {
                    completion(false, "HTTP 400 (\(ms)ms)：该中转站/模型不支持 reasoning_effort=\"\(cfg.llmReasoningEffort)\"，建议将「推理强度」改选为「不传（模型默认）」。\n原始报错: \(preview)")
                } else {
                    completion(false, "HTTP \(status) (\(ms)ms): \(preview)")
                }
                return
            }
            if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let choices = root["choices"] as? [[String: Any]],
               let msg = choices.first?["message"] as? [String: Any] {
                let rawText = extractMessageText(from: msg) ?? ""
                let cleanText = stripThinkBlocks(rawText)
                let usage = root["usage"] as? [String: Any]
                let compDetails = usage?["completion_tokens_details"] as? [String: Any]
                let reasoningTokens = (compDetails?["reasoning_tokens"] as? Int) ?? (usage?["reasoning_tokens"] as? Int)
                let hasReasoningContent = ((msg["reasoning_content"] as? String)?.isEmpty == false) || ((msg["reasoning"] as? String)?.isEmpty == false)

                let effortLabel = cfg.llmReasoningEffort.isEmpty ? "默认" : cfg.llmReasoningEffort
                var reasoningNote = ""
                if let rt = reasoningTokens {
                    reasoningNote = " · 推理 token: \(rt)"
                } else if hasReasoningContent {
                    reasoningNote = " · 已返回思维链"
                }

                if cleanText.isEmpty && (hasReasoningContent || (reasoningTokens ?? 0) > 0) {
                    completion(false, "连通但正文为空 (\(ms)ms)\(reasoningNote)：推理过程耗尽了输出额度，建议将推理强度调低为 low 或 none。")
                } else {
                    completion(true, "连通正常 (\(ms)ms) · 模型 \(cfg.llmModel) (推理强度: \(effortLabel))\(reasoningNote)\n返回: \(cleanText.prefix(80))")
                }
            } else {
                completion(false, "HTTP 200 但响应非 OpenAI choices 格式 (\(ms)ms)")
            }
        }.resume()
    }
}

// ============================================================================
// MARK: - 协调器：接入 AppWatcher 后台扫描周期（零阻塞 / 防死循环）
// ============================================================================

final class SwarmAutoResumeCoordinator {
    private let scanner = SwarmBoardScanner()
    private let lock = NSLock()

    private var lastBoardScanAt: Date = .distantPast
    private var lastSidebarScrollAt: Date = .distantPast
    private var stoppedFirstSeen: [String: Date] = [:]
    private var resumeHistory: [String: (count: Int, lastAt: Date)] = [:]
    private var wakeHistory: [String: (count: Int, lastAt: Date)] = [:]
    private var recentBoardWakes: [String: [Date]] = [:]
    private var respawnHistory: [String: (count: Int, lastAt: Date)] = [:]
    private var recentBoardRespawns: [String: [Date]] = [:]
    private var spawnedNamesByBoard: [String: Set<String>] = [:]
    private var poisonedConversationIds = Set<String>()
    private var poisonedTitleKeys = Set<String>()
    private var waitHumanNotified: [String: Date] = [:]
    private var limitReachedNotified = Set<String>()
    private var blueDotInspected: [String: (fingerprint: String, action: SwarmResumeAction, checkedAt: Date)] = [:]
    private var inFlightTaskKey: String? = nil

    // 手动触发「立即巡检」标志（可绕过 scanInterval、stoppedGrace 与滚动冷却）
    private var forceScanRequested: Bool = false
    private var lastYieldedToSupervisor: Bool = false

    var hasForcedScanPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return forceScanRequested
    }

    func requestImmediateScan() {
        lock.lock()
        forceScanRequested = true
        lastBoardScanAt = .distantPast
        lastSidebarScrollAt = .distantPast
        lock.unlock()
    }

    func resetLimits() {
        lock.lock()
        resumeHistory.removeAll()
        wakeHistory.removeAll()
        recentBoardWakes.removeAll()
        respawnHistory.removeAll()
        recentBoardRespawns.removeAll()
        spawnedNamesByBoard.removeAll()
        poisonedConversationIds.removeAll()
        poisonedTitleKeys.removeAll()
        waitHumanNotified.removeAll()
        limitReachedNotified.removeAll()
        stoppedFirstSeen.removeAll()
        blueDotInspected.removeAll()
        lastSidebarScrollAt = .distantPast
        lock.unlock()
    }

    private func markPoisoned(conversationId: String, title: String) {
        let tKey = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.lock()
        poisonedConversationIds.insert(conversationId)
        if !tKey.isEmpty { poisonedTitleKeys.insert(tKey) }
        lock.unlock()
    }

    func isPoisoned(conversationId: String, title: String) -> Bool {
        let tKey = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.lock()
        defer { lock.unlock() }
        return poisonedConversationIds.contains(conversationId) || (!tKey.isEmpty && poisonedTitleKeys.contains(tKey))
    }

    /// 计算该看板下一个全局唯一的新 Worker 名称（如 auth-refactor-w5），彻底杜绝与侧边栏旧会话重名冲突
    func nextFreshWorkerName(for board: SwarmBoardSnapshot, sidebarEntries: [DeepSidebarEntry]) -> String {
        let prefix = "\(board.swarmName)-w"
        let prefixLow = prefix.lowercased()
        var maxIdx = 0

        func scanName(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let low = trimmed.lowercased()
            guard low.hasPrefix(prefixLow) else { return }
            let suffix = String(low.dropFirst(prefixLow.count))
            if let num = Int(suffix), num > maxIdx {
                maxIdx = num
            }
        }

        for n in board.knownWorkerNames { scanName(n) }
        for e in sidebarEntries { scanName(e.info.title) }
        lock.lock()
        let prevSpawned = spawnedNamesByBoard[board.boardFile] ?? []
        lock.unlock()
        for n in prevSpawned { scanName(n) }

        return "\(prefix)\(maxIdx + 1)"
    }

    /// 由 AppWatcher 在每次常规扫描尾声调用（仅在无红旗活跃、用户空闲时执行，绝不阻塞 scanQueue）
    /// 三级优先级：1) Swarm in_progress 断流续跑 -> 2) 新解锁 RUNNABLE 自动换新干净窗口（或降级唤醒年轻会话） -> 3) 蓝点（准备就绪）逐一核查清理与普通蓝点中断续跑
    func tick(
        config: Config,
        app: NSRunningApplication,
        allSidebarEntries: [(info: SidebarConversationInfo, element: AXUIElement)],
        windowTitles: [String],
        candidateWindows: [AXUIElement],
        isUserInteracting: Bool,
        currentOpenId: String?,
        currentOpenTitle: String?,
        isCancelled: @escaping () -> Bool,
        windowsProvider: @escaping () -> [AXUIElement],
        isUserInteractingProvider: @escaping ([AXUIElement]) -> Bool,
        findLiveSidebarButton: @escaping (String, String) -> AXUIElement?,
        onEvent: @escaping (String, String, PendingReviewItem?) -> Void,
        onScheduleReturn: @escaping (String, String) -> Void
    ) {
        let cfg = config.swarmAutoResume
        let now = Date()
        lock.lock()
        let forced = forceScanRequested
        let busy = (inFlightTaskKey != nil)
        let sinceLast = now.timeIntervalSince(lastBoardScanAt)
        let sinceScroll = now.timeIntervalSince(lastSidebarScrollAt)
        if !forced && (!cfg.isEnabled || busy || sinceLast < cfg.scanIntervalSec) {
            lock.unlock()
            return
        }
        if busy {
            lock.unlock()
            return
        }
        lock.unlock()

        // 当外部 swarm-dashboard Supervisor 在线（或正在批量开窗）时，内置巡检自动让权避免重复发消息/开窗；一旦外部停止则自动接管
        if !forced {
            if SwarmLauncherLock.isActive() { return }
            if ExternalSupervisorLease.isActive() {
                lock.lock()
                let shouldLog = !lastYieldedToSupervisor
                lastYieldedToSupervisor = true
                lock.unlock()
                if shouldLog {
                    Logger.log("SWARM", "检测到外部 Swarm Dashboard Supervisor 已接管编排，内置自动续跑暂时让权（仅保留审批守护与 AX Bridge）。")
                }
                return
            } else {
                lock.lock()
                let wasYielded = lastYieldedToSupervisor
                lastYieldedToSupervisor = false
                lock.unlock()
                if wasYielded {
                    Logger.log("SWARM", "外部 Supervisor 已离线或暂停，GeminiAXBridge 内置断点续跑自动接回。")
                }
            }
        }

        // 在非强制模式下，确认用户空闲超过 idleBeforeResumeSec，避免打扰人工操作（此时不消耗 lastBoardScanAt，空闲后立刻可扫！）
        if !forced {
            if isUserInteracting { return }
            let idleSec = AXHelper.secondsSinceLastUserInput()
            if app.isActive && idleSec < cfg.idleBeforeResumeSec { return }
        }

        lock.lock()
        forceScanRequested = false
        lastBoardScanAt = now
        lock.unlock()

        let boards = scanner.scanBoards(extraRoots: cfg.swarm_board_roots ?? [])
        let activeTasks = boards.flatMap { $0.inProgressTasks }

        // 清理已经不在 in_progress 列表里的陈旧追踪键
        let activeKeys = Set(activeTasks.map { $0.trackingKey })
        lock.lock()
        stoppedFirstSeen = stoppedFirstSeen.filter { activeKeys.contains($0.key) }
        waitHumanNotified = waitHumanNotified.filter { activeKeys.contains($0.key) }
        limitReachedNotified = limitReachedNotified.intersection(activeKeys)
        lock.unlock()

        // 封装统一的三级分发器（严格按侧边栏自上而下顺序，命中顶部候选则完全不滚屏）
        func tryDispatch(entries: [DeepSidebarEntry], scrollBar: AXUIElement?) -> Bool {
            // 优先级 1：看板 in_progress 但侧边栏已停的 Swarm Worker 断点续跑
            if let target = selectInProgressTarget(
                activeTasks: activeTasks,
                entries: entries,
                config: config,
                cfg: cfg,
                now: now,
                forced: forced,
                onEvent: onEvent
            ) {
                handleInProgressTarget(
                    target: target,
                    scrollBar: scrollBar,
                    config: config,
                    cfg: cfg,
                    windowTitles: windowTitles,
                    candidateWindows: candidateWindows,
                    currentOpenId: currentOpenId,
                    currentOpenTitle: currentOpenTitle,
                    forced: forced,
                    isCancelled: isCancelled,
                    windowsProvider: windowsProvider,
                    isUserInteractingProvider: isUserInteractingProvider,
                    findLiveSidebarButton: findLiveSidebarButton,
                    onEvent: onEvent,
                    onScheduleReturn: onScheduleReturn
                )
                return true
            }

            // 优先级 2A（默认开启）：已开跑看板有新解锁 RUNNABLE 任务 -> 直接换新干净窗口接力（绝不复用老长会话，根治 POLICY_DECISION_DENY）
            if cfg.isRespawnFreshWindowEnabled,
               let boardToRespawn = selectBoardForFreshRespawn(
                   boards: boards,
                   cfg: cfg,
                   now: now,
                   forced: forced,
                   isUserInteracting: isUserInteracting
               ) {
                handleFreshWindowRespawn(
                    board: boardToRespawn,
                    sidebarEntries: entries,
                    config: config,
                    cfg: cfg,
                    currentOpenId: currentOpenId,
                    currentOpenTitle: currentOpenTitle,
                    isCancelled: isCancelled,
                    onEvent: onEvent,
                    onScheduleReturn: onScheduleReturn
                )
                return true
            }

            // 优先级 2B（降级选项）：仅当关闭「换新窗口」且开启「唤醒老会话」时，才唤醒干满 < maxTasksPerSession 的年轻空闲 Worker
            if !cfg.isRespawnFreshWindowEnabled && cfg.isWakeIdleSwarmWorkersEnabled,
               let wakeup = selectTopIdleWakeupTarget(
                   boards: boards,
                   in: entries,
                   config: config,
                   cfg: cfg,
                   now: now,
                   forced: forced
               ) {
                handleIdleWakeupTarget(
                    board: wakeup.board,
                    entry: wakeup.entry,
                    scrollBar: scrollBar,
                    config: config,
                    cfg: cfg,
                    windowTitles: windowTitles,
                    candidateWindows: candidateWindows,
                    currentOpenId: currentOpenId,
                    currentOpenTitle: currentOpenTitle,
                    forced: forced,
                    isCancelled: isCancelled,
                    windowsProvider: windowsProvider,
                    isUserInteractingProvider: isUserInteractingProvider,
                    findLiveSidebarButton: findLiveSidebarButton,
                    onEvent: onEvent,
                    onScheduleReturn: onScheduleReturn
                )
                return true
            }

            // 优先级 3：蓝点（准备就绪）逐一核查与清理（自上而下；Swarm 已完工蓝点做工具策略拦截体检并清点，普通蓝点做严格中断研判）
            if cfg.isBlueDotGeneralChatsEnabled,
               let blueTarget = selectNextBlueDotTarget(
                   entries: entries,
                   boards: boards,
                   config: config,
                   cfg: cfg,
                   now: now,
                   forced: forced
               ) {
                if blueTarget.isSwarmWorker {
                    handleFinishedSwarmBlueDotCheck(
                        entry: blueTarget.entry,
                        scrollBar: scrollBar,
                        config: config,
                        windowTitles: windowTitles,
                        candidateWindows: candidateWindows,
                        currentOpenId: currentOpenId,
                        currentOpenTitle: currentOpenTitle,
                        isCancelled: isCancelled,
                        windowsProvider: windowsProvider,
                        findLiveSidebarButton: findLiveSidebarButton,
                        onEvent: onEvent,
                        onScheduleReturn: onScheduleReturn
                    )
                } else {
                    handleGeneralBlueDotTarget(
                        entry: blueTarget.entry,
                        scrollBar: scrollBar,
                        config: config,
                        cfg: cfg,
                        windowTitles: windowTitles,
                        candidateWindows: candidateWindows,
                        currentOpenId: currentOpenId,
                        currentOpenTitle: currentOpenTitle,
                        forced: forced,
                        isCancelled: isCancelled,
                        windowsProvider: windowsProvider,
                        isUserInteractingProvider: isUserInteractingProvider,
                        findLiveSidebarButton: findLiveSidebarButton,
                        onEvent: onEvent,
                        onScheduleReturn: onScheduleReturn
                    )
                }
                return true
            }

            return false
        }

        // 第一步：开始新一轮审查前，若侧边栏不在最顶部（且开启了自动滚动且用户空闲），先归顶到 0.0 从最上方最新会话看起
        let checkInteracting: () -> Bool = {
            if forced { return false }
            let wins = windowsProvider()
            return isUserInteractingProvider(wins)
        }
        let topScan = SwarmSidebarScanner.collectAllEntries(
            in: candidateWindows,
            fallbackEntries: allSidebarEntries,
            allowScroll: false,
            ensureStartAtTop: cfg.isAutoScrollSidebarEnabled,
            isCancelled: isCancelled,
            isUserInteracting: checkInteracting
        )
        if tryDispatch(entries: topScan.entries, scrollBar: topScan.scrollBar) {
            return
        }

        // 第二步：仅在真正存在「缺失未找到的活跃/待唤醒 Worker」或「零滚动结果尚未越过蓝点区」时才驱动侧边栏向下滚动；
        // 避免已有未启动看板（如 knownWorkers=0）或全员忙碌时每 15 秒无意义上下空滚！
        let missingInProgressWorker = activeTasks.contains { task in
            matchDeepSidebarEntry(for: task.assignee, in: topScan.entries) == nil
        }
        let missingIdleWorkerForRunnableBoard = cfg.isWakeIdleSwarmWorkersEnabled && boards.contains { board in
            guard !board.runnableTasks.isEmpty else { return false }
            let busySet = Set(board.inProgressTasks.map { $0.assignee.lowercased() })
            let idleKnownWorkers = board.knownWorkerNames.filter { !busySet.contains($0.lowercased()) }
            guard !idleKnownWorkers.isEmpty else { return false }
            return idleKnownWorkers.contains { workerName in
                matchDeepSidebarEntry(for: workerName, in: topScan.entries) == nil
            }
        }
        let topAlreadyPassedBlueZone: Bool = {
            guard topScan.entries.count >= 8 else { return false }
            let tail = topScan.entries.suffix(6)
            return !tail.contains { $0.info.isReady || $0.info.isInProgress || $0.info.isFlagged }
        }()
        let needScrollForMissingWorker = (missingInProgressWorker || missingIdleWorkerForRunnableBoard) && (forced || sinceScroll >= 60.0)
        let needScrollForBlueDots = cfg.isBlueDotGeneralChatsEnabled && !topAlreadyPassedBlueZone && (forced || sinceScroll >= 120.0)
        let shouldAutoScroll = cfg.isAutoScrollSidebarEnabled && !isCancelled() && !checkInteracting() && (
            needScrollForMissingWorker || needScrollForBlueDots
        )

        if shouldAutoScroll {
            lock.lock()
            lastSidebarScrollAt = now
            lock.unlock()
            let scrolledScan = SwarmSidebarScanner.collectAllEntries(
                in: candidateWindows,
                fallbackEntries: allSidebarEntries,
                allowScroll: true,
                isCancelled: isCancelled,
                isUserInteracting: checkInteracting
            )
            let blueCount = scrolledScan.entries.filter { $0.info.isReady }.count
            let stopDesc = scrolledScan.stoppedEarlyAt.map { String(format: "%.0f%% 处无蓝点早停", $0 * 100) } ?? "扫完"
            Logger.log("SWARM", "自顶向下温和滚扫完成（\(stopDesc)）：共扫描 \(scrolledScan.entries.count) 个会话，蓝点 \(blueCount) 个。")
            if tryDispatch(entries: scrolledScan.entries, scrollBar: scrolledScan.scrollBar) {
                return
            }
        }

        if forced {
            var taskStates: [String] = []
            for t in activeTasks {
                if let e = matchDeepSidebarEntry(for: t.assignee, in: topScan.entries) {
                    let st = e.info.isInProgress ? "在跑" : (e.info.isFlagged ? "红旗" : (isPoisoned(conversationId: e.info.id, title: e.info.title) ? "已封禁拉黑" : "已停/冷却中"))
                    taskStates.append("\(t.assignee)#\(t.taskId)=\(st)")
                } else {
                    taskStates.append("\(t.assignee)#\(t.taskId)=未见侧边栏")
                }
            }
            let blueCount = topScan.entries.filter { $0.info.isReady }.count
            Logger.log("SWARM", "手动巡检完成：无可立即动作项（in_progress=\(activeTasks.count)，蓝点=\(blueCount)，已扫会话=\(topScan.entries.count)）| 明细: \(taskStates.joined(separator: ", "))")
            onEvent("SWARM_INFO", "巡检完成：\(activeTasks.count) 路在跑，蓝点 \(blueCount)", nil)
        }
    }

    // MARK: - 优先级 1：Swarm in_progress 续跑

    private func selectInProgressTarget(
        activeTasks: [SwarmInProgressTask],
        entries: [DeepSidebarEntry],
        config: Config,
        cfg: SwarmAutoResumeConfig,
        now: Date,
        forced: Bool,
        onEvent: @escaping (String, String, PendingReviewItem?) -> Void
    ) -> (task: SwarmInProgressTask, entry: DeepSidebarEntry)? {
        for task in activeTasks {
            guard let entry = matchDeepSidebarEntry(for: task.assignee, in: entries) else {
                continue
            }
            if config.isConversationExcluded(id: entry.info.id, title: entry.info.title) { continue }
            if isPoisoned(conversationId: entry.info.id, title: entry.info.title) { continue }
            if entry.info.isInProgress || entry.info.isFlagged {
                lock.lock()
                stoppedFirstSeen.removeValue(forKey: task.trackingKey)
                lock.unlock()
                continue
            }

            lock.lock()
            let firstSeen = stoppedFirstSeen[task.trackingKey] ?? {
                stoppedFirstSeen[task.trackingKey] = now
                return now
            }()
            let hist = resumeHistory[task.trackingKey]
            let prevWaitHuman = waitHumanNotified[task.trackingKey]
            let limitAlerted = limitReachedNotified.contains(task.trackingKey)
            lock.unlock()

            if !forced && now.timeIntervalSince(firstSeen) < cfg.stoppedGraceSec {
                continue
            }
            if !forced, let whAt = prevWaitHuman, now.timeIntervalSince(whAt) < 600.0 {
                continue
            }
            if let h = hist, h.count >= cfg.maxResumesPerTask {
                if !limitAlerted {
                    lock.lock()
                    limitReachedNotified.insert(task.trackingKey)
                    lock.unlock()
                    let msg = "Swarm 任务 #\(task.taskId)「\(task.assignee)」已自动续跑 \(h.count) 次仍中断，已熔断停手，请人工检查"
                    Logger.log("SWARM-LIMIT", msg)
                    let review = PendingReviewItem(
                        key: "swarm_limit:\(task.trackingKey)",
                        timestamp: now,
                        conversationId: entry.info.id,
                        conversationTitle: entry.info.title,
                        toolName: "Swarm 续跑熔断",
                        tier: "SWARM-Limit",
                        reason: msg,
                        isErrorAlert: true
                    )
                    onEvent("ALERT", "Swarm 达上限: \(task.assignee)", review)
                }
                continue
            }
            if !forced, let h = hist, now.timeIntervalSince(h.lastAt) < cfg.cooldownPerTaskSec {
                continue
            }
            return (task, entry)
        }
        return nil
    }

    private func handleInProgressTarget(
        target: (task: SwarmInProgressTask, entry: DeepSidebarEntry),
        scrollBar: AXUIElement?,
        config: Config,
        cfg: SwarmAutoResumeConfig,
        windowTitles: [String],
        candidateWindows: [AXUIElement],
        currentOpenId: String?,
        currentOpenTitle: String?,
        forced: Bool,
        isCancelled: @escaping () -> Bool,
        windowsProvider: @escaping () -> [AXUIElement],
        isUserInteractingProvider: @escaping ([AXUIElement]) -> Bool,
        findLiveSidebarButton: @escaping (String, String) -> AXUIElement?,
        onEvent: @escaping (String, String, PendingReviewItem?) -> Void,
        onScheduleReturn: @escaping (String, String) -> Void
    ) {
        lock.lock()
        inFlightTaskKey = target.task.trackingKey
        lock.unlock()

        let alreadyOpen = target.entry.info.isSelected ||
            AXHelper.windowTitleMatchesConversation(convTitle: target.entry.info.title, windowTitles: windowTitles)

        if !alreadyOpen {
            let switched = SwarmSidebarScanner.activateEntry(
                target.entry,
                scrollBar: scrollBar,
                windowsProvider: windowsProvider,
                findLiveSidebarButton: findLiveSidebarButton
            )
            if !switched {
                Logger.log("SWARM-WARN", "后台切至中断会话「\(target.entry.info.title)」失败")
                releaseInFlight()
                return
            }
            usleep(550_000)
        }

        let liveWinsNow = windowsProvider()
        let chatSnap = SwarmChatInspector.inspectActiveChat(in: liveWinsNow.isEmpty ? candidateWindows : liveWinsNow)
        if chatSnap.isStreaming {
            Logger.log("SWARM", "切入「\(target.entry.info.title)」后确认仍在流式输出中，跳过。")
            scheduleReturnIfNeeded(alreadyOpen: alreadyOpen, config: config, prevId: currentOpenId, prevTitle: currentOpenTitle, targetId: target.entry.info.id, onScheduleReturn: onScheduleReturn)
            releaseInFlight()
            return
        }

        let finishVerdict: (SwarmJudgeVerdict) -> Void = { [weak self] verdict in
            guard let self = self else { return }
            defer { self.releaseInFlight() }
            guard !isCancelled() else { return }

            Logger.log("SWARM-JUDGE", "[\(verdict.source)] \(target.task.assignee) #\(target.task.taskId) -> \(verdict.action.rawValue) | 原因: \(verdict.reason)")

            switch verdict.action {
            case .continue:
                let liveWindows = windowsProvider()
                guard !liveWindows.isEmpty else {
                    Logger.log("SWARM-WARN", "续跑发送前未发现可用窗口，本轮放弃")
                    return
                }
                if !forced && isUserInteractingProvider(liveWindows) {
                    Logger.log("SWARM", "检测到用户正在操作目标应用，推迟「\(target.task.assignee)」自动续跑")
                    return
                }
                let liveTitles = liveWindows.map { AXHelper.normalizeText(AXHelper.title($0)) }
                let stillOnTarget = AXHelper.windowTitleMatchesConversation(convTitle: target.entry.info.title, windowTitles: liveTitles)
                if !stillOnTarget {
                    let ok = SwarmSidebarScanner.activateEntry(target.entry, scrollBar: scrollBar, windowsProvider: windowsProvider, findLiveSidebarButton: findLiveSidebarButton)
                    if !ok {
                        Logger.log("SWARM-WARN", "续跑发送前重切「\(target.entry.info.title)」失败，本轮放弃")
                        return
                    }
                    usleep(450_000)
                }
                guard !isCancelled() else { return }
                let res = SwarmChatInspector.sendBackgroundReply(text: verdict.reply, in: liveWindows, dryRun: config.dryRun)
                if res.sent {
                    self.lock.lock()
                    let prevCount = self.resumeHistory[target.task.trackingKey]?.count ?? 0
                    self.resumeHistory[target.task.trackingKey] = (prevCount + 1, Date())
                    self.stoppedFirstSeen.removeValue(forKey: target.task.trackingKey)
                    self.lock.unlock()
                    Logger.log("SWARM-RESUME", "✅ \(target.task.assignee) (#\(target.task.taskId)) 第 \(prevCount + 1)/\(cfg.maxResumesPerTask) 次续跑成功: \(res.note) | \(verdict.reason)")
                    onEvent("SWARM_RESUMED", "续跑 \(target.task.assignee) #\(target.task.taskId)（\(verdict.source)）", nil)
                } else {
                    Logger.log("SWARM-WARN", "⚠️ \(target.task.assignee) (#\(target.task.taskId)) 续跑发送未完成: \(res.note)")
                }

            case .waitHuman:
                if verdict.source == "poisoned_guard" {
                    self.markPoisoned(conversationId: target.entry.info.id, title: target.entry.info.title)
                    Logger.log("SWARM-POISON", "🚫 标记拉黑触发工具策略拦截的旧会话「\(target.entry.info.title)」(\(target.entry.info.id))，不再尝试续跑。")
                }
                self.lock.lock()
                self.waitHumanNotified[target.task.trackingKey] = Date()
                self.lock.unlock()
                let review = PendingReviewItem(
                    key: "swarm_wait:\(target.task.trackingKey)",
                    timestamp: Date(),
                    conversationId: target.entry.info.id,
                    conversationTitle: target.entry.info.title,
                    toolName: verdict.source == "poisoned_guard" ? "工具策略拦截(已拉黑)" : "Swarm #\(target.task.taskId)",
                    tier: verdict.source == "poisoned_guard" ? "SWARM-Poisoned" : "SWARM-WaitHuman",
                    reason: "[\(verdict.source)] \(verdict.reason)",
                    isErrorAlert: true
                )
                onEvent("ALERT", verdict.source == "poisoned_guard" ? "旧会话触发工具策略拦截已拉黑: \(target.task.assignee)" : "Swarm 需人工: \(target.task.assignee)", review)

            case .done:
                self.lock.lock()
                self.waitHumanNotified[target.task.trackingKey] = Date()
                self.lock.unlock()
                Logger.log("SWARM", "[\(verdict.source)] 判定 \(target.task.assignee) #\(target.task.taskId) 已完成，无需续跑: \(verdict.reason)")
            }

            self.scheduleReturnIfNeeded(
                alreadyOpen: alreadyOpen,
                config: config,
                prevId: currentOpenId,
                prevTitle: currentOpenTitle,
                targetId: target.entry.info.id,
                onScheduleReturn: onScheduleReturn
            )
        }

        if cfg.isLLMEnabled && cfg.isLLMConfigured {
            SwarmResumeJudge.evaluateWithRelayLLM(cfg: cfg, task: target.task, snapshot: chatSnap, completion: finishVerdict)
        } else {
            let verdict = SwarmResumeJudge.evaluateByRules(task: target.task, snapshot: chatSnap, defaultReply: cfg.replyText)
            finishVerdict(verdict)
        }
    }

    // MARK: - 优先级 2A（默认）：已开跑看板新解锁 RUNNABLE 任务 -> 自动换新干净窗口接力（彻底避免长上下文压缩触发 POLICY_DECISION_DENY）

    private func selectBoardForFreshRespawn(
        boards: [SwarmBoardSnapshot],
        cfg: SwarmAutoResumeConfig,
        now: Date,
        forced: Bool,
        isUserInteracting: Bool
    ) -> SwarmBoardSnapshot? {
        // 开新窗需短暂切前景约 2-3s：非手动触发时严格要求用户键鼠空闲 >= idleBeforeRespawnSec
        if !forced {
            if isUserInteracting { return nil }
            let idleSec = AXHelper.secondsSinceLastUserInput()
            if idleSec < cfg.idleBeforeRespawnSec { return nil }
        }

        // 仅对「已开跑过（knownWorkerNames 非空）」且有 RUNNABLE 任务的活跃看板生效，绝不擅自启动未开工的新看板
        for board in boards {
            guard !board.knownWorkerNames.isEmpty,
                  !board.runnableTasks.isEmpty,
                  !board.projectPath.isEmpty else { continue }

            lock.lock()
            let hist = respawnHistory[board.boardFile]
            let recent = (recentBoardRespawns[board.boardFile] ?? []).filter { now.timeIntervalSince($0) < 90.0 }
            recentBoardRespawns[board.boardFile] = recent
            lock.unlock()

            // 单看板并发上限保护：当前在跑 + 最近 90s 内刚开出的新窗 < maxConcurrentWorkersPerBoard
            let effectiveBusy = board.inProgressTasks.count + recent.count
            if effectiveBusy >= cfg.maxConcurrentWorkersPerBoard { continue }
            // 不开超过当前待领任务数的多余新窗
            if recent.count >= board.runnableTasks.count { continue }
            // 单看板换新窗总次数熔断
            if let h = hist, h.count >= cfg.maxRespawnsPerBoard { continue }
            // 同看板两次开新窗冷却期（手动触发最少也防 25s 连点重开）
            let minCd = forced ? 25.0 : cfg.respawnCooldownSec
            if let h = hist, now.timeIntervalSince(h.lastAt) < minCd { continue }

            return board
        }
        return nil
    }

    private func handleFreshWindowRespawn(
        board: SwarmBoardSnapshot,
        sidebarEntries: [DeepSidebarEntry],
        config: Config,
        cfg: SwarmAutoResumeConfig,
        currentOpenId: String?,
        currentOpenTitle: String?,
        isCancelled: @escaping () -> Bool,
        onEvent: @escaping (String, String, PendingReviewItem?) -> Void,
        onScheduleReturn: @escaping (String, String) -> Void
    ) {
        let newWorkerName = nextFreshWorkerName(for: board, sidebarEntries: sidebarEntries)
        let trackKey = "respawn:\(board.boardFile):\(newWorkerName)"

        lock.lock()
        inFlightTaskKey = trackKey
        var spawnedSet = spawnedNamesByBoard[board.boardFile] ?? []
        spawnedSet.insert(newWorkerName)
        spawnedNamesByBoard[board.boardFile] = spawnedSet
        lock.unlock()

        Logger.log("SWARM-RESPAWN", "🚀 看板「\(board.swarmName)」有 \(board.runnableTasks.count) 个可执行任务（当前在跑 \(board.inProgressTasks.count)/\(cfg.maxConcurrentWorkersPerBoard)），开始换新干净窗口「\(newWorkerName)」接力...")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            defer { self.releaseInFlight() }
            guard !isCancelled() else { return }

            let nodeCandidates = ["/usr/local/bin/node", "/opt/homebrew/bin/node"]
            guard let nodeBin = nodeCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                Logger.log("SWARM-WARN", "未找到 node 可执行文件，无法自动换新窗口。")
                return
            }
            let scriptPath = "/opt/homebrew/lib/gemini-mcp/swarm_mcp/src/launch_cli.js"
            guard FileManager.default.fileExists(atPath: scriptPath) else {
                Logger.log("SWARM-WARN", "未找到 launch_cli.js (\(scriptPath))，无法自动换新窗口。")
                return
            }

            var args: [String] = [
                scriptPath,
                "1",
                board.projectPath,
                "--swarm", board.swarmName,
                "--names", newWorkerName,
                "--cli",
                "--no-return"
            ]
            if config.dryRun {
                args.append("--dry-run")
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: nodeBin)
            proc.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            proc.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            do {
                try proc.run()
                proc.waitUntilExit()
            } catch {
                Logger.log("SWARM-WARN", "启动新窗口进程失败: \(error.localizedDescription)")
                return
            }

            let outStr = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let ok = (proc.terminationStatus == 0)

            if ok {
                let now = Date()
                self.lock.lock()
                let prev = self.respawnHistory[board.boardFile]?.count ?? 0
                self.respawnHistory[board.boardFile] = (prev + 1, now)
                var arr = self.recentBoardRespawns[board.boardFile] ?? []
                arr.append(now)
                self.recentBoardRespawns[board.boardFile] = arr
                self.lock.unlock()

                let modeTag = config.dryRun ? "[DRY-RUN] " : ""
                Logger.log("SWARM-RESPAWN", "✅ \(modeTag)已换新干净窗口「\(newWorkerName)」接力「\(board.swarmName)」（第 \(prev + 1)/\(cfg.maxRespawnsPerBoard) 次换窗）")
                onEvent("SWARM_RESPAWNED", "\(modeTag)换新窗 \(newWorkerName) 接新任务", nil)
            } else {
                let detail = AXHelper.normalizeText(!errStr.isEmpty ? errStr : outStr, maxLength: 200)
                Logger.log("SWARM-WARN", "⚠️ 换新窗口「\(newWorkerName)」失败 (exit=\(proc.terminationStatus)): \(detail)")
                // 记录一次冷却时间戳防失败死循环
                self.lock.lock()
                let prev = self.respawnHistory[board.boardFile]?.count ?? 0
                self.respawnHistory[board.boardFile] = (prev, Date())
                self.lock.unlock()
            }

            if let pid = currentOpenId, !pid.isEmpty, config.returnToPreviousConversation {
                onScheduleReturn(pid, currentOpenTitle ?? "")
            }
        }
    }

    // MARK: - 优先级 2B（降级选项）：看板新解锁 RUNNABLE 任务 -> 仅唤醒未满寿 (< maxTasksPerSession) 且未被封禁的年轻空闲 Worker

    private func selectTopIdleWakeupTarget(
        boards: [SwarmBoardSnapshot],
        in entries: [DeepSidebarEntry],
        config: Config,
        cfg: SwarmAutoResumeConfig,
        now: Date,
        forced: Bool
    ) -> (board: SwarmBoardSnapshot, entry: DeepSidebarEntry)? {
        let runnableBoards = boards.filter { !$0.runnableTasks.isEmpty && !$0.knownWorkerNames.isEmpty }
        guard !runnableBoards.isEmpty else { return nil }

        // 先按已完成任务数从少到多、蓝点优先、侧边栏位置靠上优先筛选年轻会话
        var eligible: [(board: SwarmBoardSnapshot, entry: DeepSidebarEntry, completed: Int, sidebarIdx: Int)] = []

        for board in runnableBoards {
            lock.lock()
            let recent = (recentBoardWakes[board.boardFile] ?? []).filter { now.timeIntervalSince($0) < 45.0 }
            recentBoardWakes[board.boardFile] = recent
            lock.unlock()
            if !forced && recent.count >= board.runnableTasks.count {
                continue
            }

            let busyAssignees = Set(board.inProgressTasks.map { $0.assignee.lowercased() })
            let sig = board.runnableSignature

            for (idx, entry) in entries.enumerated() {
                guard !entry.info.isInProgress && !entry.info.isFlagged else { continue }
                guard !config.isConversationExcluded(id: entry.info.id, title: entry.info.title) else { continue }
                guard !isPoisoned(conversationId: entry.info.id, title: entry.info.title) else { continue }
                guard entryBelongsToBoard(entry.info.title, board: board, allBoards: boards) else { continue }
                let tLow = entry.info.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if busyAssignees.contains(tLow) { continue }

                // 寿命上限：已经干满 maxTasksPerSession（默认 2）个任务的老长会话自动退役，绝不再复用！
                let doneCount = board.completedCount(for: entry.info.title)
                if doneCount >= cfg.maxTasksPerSession { continue }

                let wakeKey = "wake:\(board.boardFile):\(entry.info.id):\(sig)"
                let workerCooldownKey = "wake_worker:\(board.boardFile):\(entry.info.id)"
                lock.lock()
                let sigHist = wakeHistory[wakeKey]
                let workerHist = wakeHistory[workerCooldownKey]
                lock.unlock()

                if let sh = sigHist, sh.count >= 2 { continue }
                let minCooldown = forced ? 60.0 : cfg.cooldownPerTaskSec
                if let wh = workerHist, now.timeIntervalSince(wh.lastAt) < minCooldown { continue }

                eligible.append((board, entry, doneCount, idx))
            }
        }

        eligible.sort { a, b in
            if a.completed != b.completed { return a.completed < b.completed }
            if a.entry.info.isReady != b.entry.info.isReady {
                return a.entry.info.isReady && !b.entry.info.isReady
            }
            return a.sidebarIdx < b.sidebarIdx
        }
        guard let top = eligible.first else { return nil }
        return (top.board, top.entry)
    }

    private func handleIdleWakeupTarget(
        board: SwarmBoardSnapshot,
        entry: DeepSidebarEntry,
        scrollBar: AXUIElement?,
        config: Config,
        cfg: SwarmAutoResumeConfig,
        windowTitles: [String],
        candidateWindows: [AXUIElement],
        currentOpenId: String?,
        currentOpenTitle: String?,
        forced: Bool,
        isCancelled: @escaping () -> Bool,
        windowsProvider: @escaping () -> [AXUIElement],
        isUserInteractingProvider: @escaping ([AXUIElement]) -> Bool,
        findLiveSidebarButton: @escaping (String, String) -> AXUIElement?,
        onEvent: @escaping (String, String, PendingReviewItem?) -> Void,
        onScheduleReturn: @escaping (String, String) -> Void
    ) {
        let sig = board.runnableSignature
        let wakeKey = "wake:\(board.boardFile):\(entry.info.id):\(sig)"
        let workerCooldownKey = "wake_worker:\(board.boardFile):\(entry.info.id)"

        lock.lock()
        inFlightTaskKey = wakeKey
        lock.unlock()
        defer { releaseInFlight() }

        let alreadyOpen = entry.info.isSelected ||
            AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: windowTitles)

        if !alreadyOpen {
            let switched = SwarmSidebarScanner.activateEntry(
                entry,
                scrollBar: scrollBar,
                windowsProvider: windowsProvider,
                findLiveSidebarButton: findLiveSidebarButton
            )
            if !switched {
                Logger.log("SWARM-WARN", "后台切至待唤醒 Worker「\(entry.info.title)」失败")
                return
            }
            usleep(550_000)
        }

        guard !isCancelled() else { return }
        let liveWins = windowsProvider()
        let activeWins = liveWins.isEmpty ? candidateWindows : liveWins

        // 发送前二次核验：确认未被打断且当前窗口标题确实是目标 Worker，绝不误发到其他会话
        if !forced && isUserInteractingProvider(activeWins) {
            Logger.log("SWARM-WAKE", "检测到用户正在操作目标应用，推迟唤醒「\(entry.info.title)」")
            return
        }
        let liveTitles = activeWins.map { AXHelper.normalizeText(AXHelper.title($0)) }
        if !AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: liveTitles) {
            Logger.log("SWARM-WARN", "唤醒发送前核验当前窗口已不在「\(entry.info.title)」，取消本轮发送以防误发")
            return
        }

        let chatSnap = SwarmChatInspector.inspectActiveChat(in: activeWins)
        if chatSnap.isStreaming {
            Logger.log("SWARM-WAKE", "「\(entry.info.title)」已恢复运行，无需唤醒。")
            scheduleReturnIfNeeded(alreadyOpen: alreadyOpen, config: config, prevId: currentOpenId, prevTitle: currentOpenTitle, targetId: entry.info.id, onScheduleReturn: onScheduleReturn)
            return
        }

        // 安全硬护栏：工具策略拦截 / 额度耗尽 / 系统权限弹窗绝不唤醒
        if let hard = SwarmResumeJudge.hardPreFilterSnapshot(chatSnap) {
            if hard.source == "poisoned_guard" {
                markPoisoned(conversationId: entry.info.id, title: entry.info.title)
                Logger.log("SWARM-POISON", "🚫 唤醒体检发现旧会话「\(entry.info.title)」触发工具策略拦截 (POLICY_DECISION_DENY)，已拉黑。")
            } else {
                Logger.log("SWARM-WAKE", "跳过唤醒「\(entry.info.title)」: \(hard.reason)")
            }
            lock.lock()
            wakeHistory[workerCooldownKey] = ((wakeHistory[workerCooldownKey]?.count ?? 0) + 1, Date())
            lock.unlock()
            scheduleReturnIfNeeded(alreadyOpen: alreadyOpen, config: config, prevId: currentOpenId, prevTitle: currentOpenTitle, targetId: entry.info.id, onScheduleReturn: onScheduleReturn)
            return
        }

        // 唤醒词故意不写死具体任务号，要求调用不带 --task 的 swarmctl claim 由跨进程原子锁动态分配，彻底避免撞号
        let wakePrompt: String
        if !cfg.customWakeupReplyText.isEmpty {
            wakePrompt = cfg.customWakeupReplyText
        } else {
            wakePrompt = "看板「\(board.swarmName)」已解锁 \(board.runnableTasks.count) 个可执行任务，请直接执行不带 --task 参数的 swarmctl claim 自动领取下一个可执行任务并继续推进。"
        }

        let res = SwarmChatInspector.sendBackgroundReply(text: wakePrompt, in: activeWins, dryRun: config.dryRun)
        if res.sent {
            let now = Date()
            lock.lock()
            let prevSig = wakeHistory[wakeKey]?.count ?? 0
            wakeHistory[wakeKey] = (prevSig + 1, now)
            wakeHistory[workerCooldownKey] = ((wakeHistory[workerCooldownKey]?.count ?? 0) + 1, now)
            var arr = recentBoardWakes[board.boardFile] ?? []
            arr.append(now)
            recentBoardWakes[board.boardFile] = arr
            lock.unlock()
            Logger.log("SWARM-WAKE", "✅ 已唤醒空闲 Worker「\(entry.info.title)」认领「\(board.swarmName)」新任务（当前 runnable=\(board.runnableTasks.count)）: \(res.note)")
            onEvent("SWARM_WOKEN", "唤醒 \(entry.info.title) 领新任务（\(board.runnableTasks.count) 个可领）", nil)
        } else {
            Logger.log("SWARM-WARN", "⚠️ 唤醒空闲 Worker「\(entry.info.title)」未完成: \(res.note)")
        }

        scheduleReturnIfNeeded(
            alreadyOpen: alreadyOpen,
            config: config,
            prevId: currentOpenId,
            prevTitle: currentOpenTitle,
            targetId: entry.info.id,
            onScheduleReturn: onScheduleReturn
        )
    }

    // MARK: - 优先级 3：所有蓝点（准备就绪）会话逐一核查与清理（自上而下）

    private func selectNextBlueDotTarget(
        entries: [DeepSidebarEntry],
        boards: [SwarmBoardSnapshot],
        config: Config,
        cfg: SwarmAutoResumeConfig,
        now: Date,
        forced: Bool
    ) -> (entry: DeepSidebarEntry, isSwarmWorker: Bool)? {
        let busyAssignees = Set(boards.flatMap { $0.inProgressTasks }.map { $0.assignee.lowercased() })

        for entry in entries {
            // 必须带有蓝色圆点（准备就绪 / Ready），且未在跑、无红旗、非当前已打开会话
            guard entry.info.isReady, !entry.info.isInProgress, !entry.info.isFlagged, !entry.info.isSelected else {
                continue
            }
            guard !config.isConversationExcluded(id: entry.info.id, title: entry.info.title) else { continue }
            guard !isPoisoned(conversationId: entry.info.id, title: entry.info.title) else { continue }

            let isSwarm = isAnySwarmWorkerTitle(entry.info.title, boards: boards)
            // 若该 Swarm Worker 仍挂着 in_progress 任务，留给优先级 1 处理，不在优先级 3 误清蓝点
            if isSwarm && busyAssignees.contains(entry.info.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                continue
            }

            let key = "bluedot:\(entry.info.id)"
            lock.lock()
            let prevInspected = blueDotInspected[entry.info.id]
            let hist = resumeHistory[key]
            lock.unlock()

            if !forced, let prev = prevInspected, now.timeIntervalSince(prev.checkedAt) < 600.0 {
                continue
            }
            if !isSwarm, let h = hist, h.count >= cfg.maxResumesPerTask {
                continue
            }
            if !isSwarm, !forced, let h = hist, now.timeIntervalSince(h.lastAt) < cfg.cooldownPerTaskSec {
                continue
            }
            return (entry, isSwarm)
        }
        return nil
    }

    /// 核查并清理已完工/休眠的 Swarm Worker 蓝点：进入确认是否触发工具策略拦截或异常；若正常完工，点入后蓝点自动清除并切回原会话
    private func handleFinishedSwarmBlueDotCheck(
        entry: DeepSidebarEntry,
        scrollBar: AXUIElement?,
        config: Config,
        windowTitles: [String],
        candidateWindows: [AXUIElement],
        currentOpenId: String?,
        currentOpenTitle: String?,
        isCancelled: @escaping () -> Bool,
        windowsProvider: @escaping () -> [AXUIElement],
        findLiveSidebarButton: @escaping (String, String) -> AXUIElement?,
        onEvent: @escaping (String, String, PendingReviewItem?) -> Void,
        onScheduleReturn: @escaping (String, String) -> Void
    ) {
        let trackKey = "swarm_bluedot:\(entry.info.id)"
        lock.lock()
        inFlightTaskKey = trackKey
        lock.unlock()
        defer { releaseInFlight() }

        let alreadyOpen = entry.info.isSelected ||
            AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: windowTitles)

        if !alreadyOpen {
            let switched = SwarmSidebarScanner.activateEntry(
                entry,
                scrollBar: scrollBar,
                windowsProvider: windowsProvider,
                findLiveSidebarButton: findLiveSidebarButton
            )
            if !switched {
                Logger.log("SWARM-BLUEDOT", "后台切至已完工 Swarm 蓝点「\(entry.info.title)」失败")
                return
            }
            usleep(480_000)
        }

        guard !isCancelled() else { return }
        let liveWins = windowsProvider()
        let chatSnap = SwarmChatInspector.inspectActiveChat(in: liveWins.isEmpty ? candidateWindows : liveWins)
        let fp = buildReplyFingerprint(chatSnap)

        if let hard = SwarmResumeJudge.hardPreFilterSnapshot(chatSnap) {
            lock.lock()
            blueDotInspected[entry.info.id] = (fp, .waitHuman, Date())
            lock.unlock()
            if hard.source == "poisoned_guard" {
                markPoisoned(conversationId: entry.info.id, title: entry.info.title)
                Logger.log("SWARM-POISON", "🚫 蓝点体检发现「\(entry.info.title)」触发工具策略拦截 (POLICY_DECISION_DENY)，已拉黑旧会话并清除蓝点。")
                let review = PendingReviewItem(
                    key: "poison:\(entry.info.id)",
                    timestamp: Date(),
                    conversationId: entry.info.id,
                    conversationTitle: entry.info.title,
                    toolName: "工具策略拦截(已拉黑)",
                    tier: "SWARM-Poisoned",
                    reason: hard.reason,
                    isErrorAlert: true
                )
                onEvent("ALERT", "旧会话触发工具策略拦截已拉黑: \(entry.info.title)", review)
            } else {
                Logger.log("SWARM-BLUEDOT", "⚠️ 已完工 Swarm 蓝点「\(entry.info.title)」含硬警告: \(hard.reason)")
            }
        } else {
            lock.lock()
            blueDotInspected[entry.info.id] = (fp, .done, Date())
            lock.unlock()
            Logger.log("SWARM-BLUEDOT", "✅ 已核查并清除已完工 Swarm 蓝点「\(entry.info.title)」（无 in_progress 任务，无异常）")
            onEvent("SWARM_INFO", "已核查清蓝点「\(AXHelper.normalizeText(entry.info.title, maxLength: 20))」", nil)
        }

        scheduleReturnIfNeeded(
            alreadyOpen: alreadyOpen,
            config: config,
            prevId: currentOpenId,
            prevTitle: currentOpenTitle,
            targetId: entry.info.id,
            onScheduleReturn: onScheduleReturn
        )
    }

    private func handleGeneralBlueDotTarget(
        entry: DeepSidebarEntry,
        scrollBar: AXUIElement?,
        config: Config,
        cfg: SwarmAutoResumeConfig,
        windowTitles: [String],
        candidateWindows: [AXUIElement],
        currentOpenId: String?,
        currentOpenTitle: String?,
        forced: Bool,
        isCancelled: @escaping () -> Bool,
        windowsProvider: @escaping () -> [AXUIElement],
        isUserInteractingProvider: @escaping ([AXUIElement]) -> Bool,
        findLiveSidebarButton: @escaping (String, String) -> AXUIElement?,
        onEvent: @escaping (String, String, PendingReviewItem?) -> Void,
        onScheduleReturn: @escaping (String, String) -> Void
    ) {
        let trackKey = "bluedot:\(entry.info.id)"
        lock.lock()
        inFlightTaskKey = trackKey
        lock.unlock()

        let alreadyOpen = entry.info.isSelected ||
            AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: windowTitles)

        if !alreadyOpen {
            let switched = SwarmSidebarScanner.activateEntry(
                entry,
                scrollBar: scrollBar,
                windowsProvider: windowsProvider,
                findLiveSidebarButton: findLiveSidebarButton
            )
            if !switched {
                Logger.log("SWARM-BLUEDOT", "后台切至蓝点会话「\(entry.info.title)」失败")
                releaseInFlight()
                return
            }
            usleep(550_000)
        }

        let liveWinsNow = windowsProvider()
        let chatSnap = SwarmChatInspector.inspectActiveChat(in: liveWinsNow.isEmpty ? candidateWindows : liveWinsNow)
        if chatSnap.isStreaming {
            scheduleReturnIfNeeded(alreadyOpen: alreadyOpen, config: config, prevId: currentOpenId, prevTitle: currentOpenTitle, targetId: entry.info.id, onScheduleReturn: onScheduleReturn)
            releaseInFlight()
            return
        }

        let fp = buildReplyFingerprint(chatSnap)
        lock.lock()
        let sameAsLast = (blueDotInspected[entry.info.id]?.fingerprint == fp)
        lock.unlock()
        if sameAsLast && !forced {
            scheduleReturnIfNeeded(alreadyOpen: alreadyOpen, config: config, prevId: currentOpenId, prevTitle: currentOpenTitle, targetId: entry.info.id, onScheduleReturn: onScheduleReturn)
            releaseInFlight()
            return
        }

        let finishVerdict: (SwarmJudgeVerdict) -> Void = { [weak self] verdict in
            guard let self = self else { return }
            defer { self.releaseInFlight() }
            guard !isCancelled() else { return }

            Logger.log("SWARM-BLUEDOT", "[\(verdict.source)] 蓝点「\(entry.info.title)」 -> \(verdict.action.rawValue) | 原因: \(verdict.reason)")
            self.lock.lock()
            self.blueDotInspected[entry.info.id] = (fp, verdict.action, Date())
            self.lock.unlock()

            switch verdict.action {
            case .continue:
                let liveWindows = windowsProvider()
                guard !liveWindows.isEmpty else { return }
                if !forced && isUserInteractingProvider(liveWindows) {
                    Logger.log("SWARM-BLUEDOT", "检测到用户正在操作目标应用，推迟蓝点会话「\(entry.info.title)」续跑")
                    return
                }
                let liveTitles = liveWindows.map { AXHelper.normalizeText(AXHelper.title($0)) }
                if !AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: liveTitles) {
                    guard SwarmSidebarScanner.activateEntry(entry, scrollBar: scrollBar, windowsProvider: windowsProvider, findLiveSidebarButton: findLiveSidebarButton) else {
                        return
                    }
                    usleep(450_000)
                }
                guard !isCancelled() else { return }
                let res = SwarmChatInspector.sendBackgroundReply(text: verdict.reply, in: liveWindows, dryRun: config.dryRun)
                if res.sent {
                    self.lock.lock()
                    let prevCount = self.resumeHistory[trackKey]?.count ?? 0
                    self.resumeHistory[trackKey] = (prevCount + 1, Date())
                    self.lock.unlock()
                    Logger.log("SWARM-RESUME", "✅ 蓝点会话「\(entry.info.title)」第 \(prevCount + 1)/\(cfg.maxResumesPerTask) 次续跑成功: \(res.note) | \(verdict.reason)")
                    onEvent("SWARM_RESUMED", "续跑蓝点「\(AXHelper.normalizeText(entry.info.title, maxLength: 20))」", nil)
                } else {
                    Logger.log("SWARM-WARN", "⚠️ 蓝点会话「\(entry.info.title)」续跑未完成: \(res.note)")
                }

            case .waitHuman:
                if verdict.source == "poisoned_guard" {
                    self.markPoisoned(conversationId: entry.info.id, title: entry.info.title)
                    Logger.log("SWARM-POISON", "🚫 蓝点会话「\(entry.info.title)」触发工具策略拦截 (POLICY_DECISION_DENY)，已拉黑。")
                }
                let review = PendingReviewItem(
                    key: "bluedot_wait:\(entry.info.id)",
                    timestamp: Date(),
                    conversationId: entry.info.id,
                    conversationTitle: entry.info.title,
                    toolName: verdict.source == "poisoned_guard" ? "工具策略拦截(已拉黑)" : "蓝点会话需确认",
                    tier: verdict.source == "poisoned_guard" ? "SWARM-Poisoned" : "BlueDot-WaitHuman",
                    reason: "[\(verdict.source)] \(verdict.reason)",
                    isErrorAlert: true
                )
                onEvent("ALERT", "蓝点需人工: \(AXHelper.normalizeText(entry.info.title, maxLength: 20))", review)

            case .done:
                // 正常完成的普通对话：静默记录，不弹窗打扰
                break
            }

            self.scheduleReturnIfNeeded(
                alreadyOpen: alreadyOpen,
                config: config,
                prevId: currentOpenId,
                prevTitle: currentOpenTitle,
                targetId: entry.info.id,
                onScheduleReturn: onScheduleReturn
            )
        }

        if cfg.isLLMEnabled && cfg.isLLMConfigured {
            SwarmResumeJudge.evaluateGeneralBlueDotWithRelayLLM(cfg: cfg, title: entry.info.title, snapshot: chatSnap, completion: finishVerdict)
        } else {
            let verdict = SwarmResumeJudge.evaluateGeneralBlueDotByRules(title: entry.info.title, snapshot: chatSnap, defaultReply: cfg.replyText)
            finishVerdict(verdict)
        }
    }

    // MARK: - 内部辅助方法

    private func buildReplyFingerprint(_ snap: GeminiChatTurnSnapshot) -> String {
        let head = String(snap.lastAssistantReply.prefix(120))
        let tail = String(snap.lastAssistantReply.suffix(120))
        return "\(snap.lastAssistantReply.count)|\(head)|\(tail)|\(snap.errorBanner ?? "")"
    }

    private func releaseInFlight() {
        lock.lock()
        inFlightTaskKey = nil
        lock.unlock()
    }

    private func scheduleReturnIfNeeded(
        alreadyOpen: Bool,
        config: Config,
        prevId: String?,
        prevTitle: String?,
        targetId: String,
        onScheduleReturn: @escaping (String, String) -> Void
    ) {
        guard !alreadyOpen,
              config.returnToPreviousConversation,
              let pid = prevId, !pid.isEmpty, pid != targetId else { return }
        onScheduleReturn(pid, prevTitle ?? "")
    }

    /// 判断侧边栏标题是否属于某个指定 Swarm 看板的 Worker（兼容已知 agent 名及 `<swarmName>-w<数字>` 命名规范；超长省略号截断时强制全局唯一匹配防跨看板误归属）
    func entryBelongsToBoard(
        _ rawTitle: String,
        board: SwarmBoardSnapshot,
        allBoards: [SwarmBoardSnapshot]? = nil
    ) -> Bool {
        let t = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !t.isEmpty else { return false }

        let strippedEllipsis: String = {
            if t.hasSuffix("...") { return String(t.dropLast(3)) }
            if t.hasSuffix("…") { return String(t.dropLast(1)) }
            return t
        }()
        let isTruncated = (strippedEllipsis != t)

        // 1) 精确匹配已知 Worker 名或 `<swarmName>-w<数字>`
        for name in board.knownWorkerNames {
            if t == name.lowercased() { return true }
        }
        let prefix = "\(board.swarmName.lowercased())-w"
        if t.hasPrefix(prefix) {
            let suffix = String(t.dropFirst(prefix.count))
            if !suffix.isEmpty && suffix.allSatisfy({ $0.isNumber }) {
                return true
            }
        }

        // 2) 省略号截断匹配：要求前缀 >= 8 字符，且在全部看板中仅唯一命中当前这 1 个看板
        if isTruncated && strippedEllipsis.count >= 8 {
            let hitsThisBoard = board.knownWorkerNames.contains { $0.lowercased().hasPrefix(strippedEllipsis) }
            guard hitsThisBoard else { return false }
            if let boards = allBoards {
                let matchedBoardFiles = Set(boards.filter { b in
                    b.knownWorkerNames.contains { $0.lowercased().hasPrefix(strippedEllipsis) } ||
                    "\(b.swarmName.lowercased())-w".hasPrefix(strippedEllipsis)
                }.map { $0.boardFile })
                if matchedBoardFiles.count > 1 {
                    return false
                }
            }
            return true
        }
        return false
    }

    func isAnySwarmWorkerTitle(_ rawTitle: String, boards: [SwarmBoardSnapshot]) -> Bool {
        for b in boards {
            if entryBelongsToBoard(rawTitle, board: b) { return true }
        }
        // 兜底匹配通用 Swarm Worker 命名后缀 `-w1`..`-w99`（防止刚创建未落盘的 Worker 被误判为普通聊天）
        let t = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t.range(of: #"^.+-w\d{1,2}$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    /// 精确匹配侧边栏会话标题与 Swarm Worker 名（兼容 Gemini 侧边栏截断省略号）
    private func matchDeepSidebarEntry(
        for assignee: String,
        in entries: [DeepSidebarEntry]
    ) -> DeepSidebarEntry? {
        let wanted = assignee.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty else { return nil }

        if let exact = entries.first(where: { $0.info.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == wanted }) {
            return exact
        }
        let prefixHits = entries.filter { entry in
            var t = entry.info.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if t.hasSuffix("...") { t = String(t.dropLast(3)) }
            else if t.hasSuffix("…") { t = String(t.dropLast(1)) }
            else { return false }
            return t.count >= 8 && wanted.hasPrefix(t)
        }
        return prefixHits.count == 1 ? prefixHits.first : nil
    }
}
