import Foundation
import AppKit
import ApplicationServices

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
    let isHandover: Bool
    let handoverBrief: String?
    let worktreePath: String?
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
        let swarmHome = ProcessInfo.processInfo.environment[BrandDefaults.swarmHomeEnvKey]
            ?? (fm.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent(BrandDefaults.defaultSwarmHomeDirName)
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
                    let prio: Int = {
                        if let n = t["priority"] as? Int { return n }
                        let s = ((t["priority"] as? String) ?? "").lowercased()
                        if s == "high" { return 2 }
                        if s == "low" { return 0 }
                        return 1
                    }()
                    let wtDict = t["worktree"] as? [String: Any]
                    let wtStatus = ((wtDict?["status"] as? String) ?? "").lowercased()
                    let wtPath = (wtDict?["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let handoverDict = t["handover"] as? [String: Any]
                    let handoverSummary = (handoverDict?["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let notesArr = (t["notes"] as? [[String: Any]]) ?? []
                    let recentNoteTexts = notesArr.suffix(4).compactMap { ($0["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    let bestNote = recentNoteTexts.reversed().first(where: {
                        $0.contains("【检查点接力】") || $0.contains("<<<SWARM_HANDOFF>>>") || $0.contains("POLICY_DECISION_DENY") || $0.contains("--session ") || $0.contains("干净新窗口接力")
                    }) ?? recentNoteTexts.last ?? ""
                    let noteHasHandover = recentNoteTexts.contains {
                        $0.contains("【检查点接力】") ||
                        $0.contains("<<<SWARM_HANDOFF>>>") ||
                        $0.lowercased().contains("policy_decision_deny") ||
                        $0.lowercased().contains("3p_tool_sybill_policy") ||
                        $0.contains("干净新窗口接力") ||
                        $0.contains("WIP handover committed")
                    }
                    let isHandover = (wtStatus == "handover") || !handoverSummary.isEmpty || noteHasHandover
                    let rawBriefSource = !handoverSummary.isEmpty ? handoverSummary : bestNote
                    let handoverBrief: String? = isHandover ? {
                        let extracted = SwarmResumeJudge.extractStructuredHandoff(from: rawBriefSource)
                        let body = extracted?.summary ?? String(rawBriefSource.prefix(700))
                        var parts: [String] = ["【检查点接力】任务 #\(taskId)（\(String(title.prefix(60)))）"]
                        if let wp = extracted?.worktreePath ?? wtPath, !wp.isEmpty, !body.contains(wp) {
                            parts.append("Worktree: \(wp)")
                        }
                        if let sess = extracted?.reviewSession, !sess.isEmpty, !body.contains(sess) {
                            parts.append("审查会话(--session): \(sess)")
                        }
                        if !body.isEmpty { parts.append(body) }
                        return String(parts.joined(separator: " | ").prefix(950))
                    }() : nil

                    runnable.append(SwarmRunnableTask(
                        boardFile: filePath,
                        swarmName: swarmName,
                        projectPath: projectPath,
                        taskId: taskId,
                        taskTitle: title,
                        priority: prio,
                        isHandover: isHandover,
                        handoverBrief: handoverBrief,
                        worktreePath: wtPath
                    ))
                }
            }
        }

        runnable.sort {
            if $0.isHandover != $1.isHandover { return $0.isHandover && !$1.isHandover }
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

struct StructuredHandoffExtract {
    let hasExplicitBlock: Bool
    let blockType: String
    let rawBlock: String
    let summary: String
    let reviewSession: String?
    let worktreePath: String?
    let projectPath: String?
    let nextStep: String
}

enum SwarmResumeJudge {
    private static func stripCodeForProseCheck(_ raw: String) -> String {
        let noFenced = raw.replacingOccurrences(of: #"(?s)```.*?```"#, with: " ", options: .regularExpression)
        return noFenced.replacingOccurrences(of: #"`[^`\n]+`"#, with: " ", options: .regularExpression)
    }

    private static func tailLines(_ text: String, maxLines: Int, maxChars: Int) -> String {
        let nonEmpty = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let joined = nonEmpty.suffix(maxLines).joined(separator: "\n")
        return String(joined.suffix(maxChars))
    }

    private static func firstRegexGroup(_ pattern: String, in text: String, options: NSRegularExpression.Options = [.caseInsensitive]) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 2 else { return nil }
        let r = m.range(at: 1)
        guard r.location != NSNotFound else { return nil }
        return ns.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func hasPolicyToken(in text: String) -> Bool {
        if firstRegexGroup(#"(?<![a-z0-9_])(3p_tool_sybill_policy|policy_decision_deny)(?![a-z0-9_])"#, in: text) != nil {
            return true
        }
        let low = text.lowercased()
        if firstRegexGroup(#"\b(sybill)\b"#, in: low) != nil && firstRegexGroup(#"\b(deny)\b"#, in: low) != nil {
            return true
        }
        if low.contains("永久拦截") && (low.contains("run_command") || low.contains("client:") || low.contains("工具") || low.contains("命令")) {
            return true
        }
        return false
    }

    private static func isPassingTestOrFixProse(_ text: String) -> Bool {
        let low = text.lowercased()
        let hasTestPass =
            low.contains("tests passed") || low.contains("test passed") ||
            low.contains("vitest") || low.contains("pytest") || low.contains("assert.") ||
            low.contains("回归测试") || low.contains("用例通过") || low.contains("单测通过")
        guard hasTestPass else { return false }
        let hasRealRefusal =
            low.contains("policy check failed") || low.contains("无法写入") || low.contains("无法执行") ||
            low.contains("无法继续") || low.contains("策略误拦") || low.contains("策略误判") ||
            low.contains("被拒绝") || low.contains("已被拦截") || low.contains("永久拦截") ||
            low.contains("已释放锁") || low.contains("退出接力") || low.contains("干净新窗口接力") ||
            low.contains("[swarm_todo]") || low.contains("<<<swarm_handoff>>>") || low.contains("<<<handoff_prompt>>>")
        return !hasRealRefusal
    }

    private static func hasActiveHandoverCue(in tailLow: String) -> Bool {
        if tailLow.contains("<<<swarm_handoff>>>") || tailLow.contains("<<<handoff_prompt>>>") {
            return true
        }
        let handoverCues = [
            "干净新窗口接力", "新窗口接力", "等待干净新窗", "等待新窗", "请换干净新窗",
            "请换新窗", "换新窗口", "接力指令", "交接提示词", "交接记录",
            "退出接力", "[swarm_todo]", "--status todo", "已退回 todo", "待新窗口接力"
        ]
        guard handoverCues.contains(where: { tailLow.contains($0) }) else { return false }
        if tailLow.contains("[swarm_done]") && !tailLow.contains("[swarm_todo]") && !tailLow.contains("接力") {
            return false
        }
        return true
    }

    /// 从回复或检查点笔记中提取结构化交接上下文（优先解析 <<<SWARM_HANDOFF>>> / <<<HANDOFF_PROMPT>>>，兼容自然语言接力段与 --session / worktree 提取）
    static func extractStructuredHandoff(from reply: String) -> StructuredHandoffExtract? {
        let raw = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }

        let rawSession = firstRegexGroup(#"--session\s+["']?([A-Za-z0-9][A-Za-z0-9._:-]{5,100})["']?"#, in: raw)
            ?? firstRegexGroup(#"\bsession_id\s*[=：:]\s*["'`]?([A-Za-z0-9][A-Za-z0-9._:-]{5,100})["'`]?"#, in: raw)
            ?? firstRegexGroup(#"\breview_session\s*[=：:]\s*["'`]?([A-Za-z0-9][A-Za-z0-9._:-]{5,100})["'`]?"#, in: raw)
        let reviewSession: String? = {
            guard let s = rawSession, !s.isEmpty else { return nil }
            let low = s.lowercased()
            return ["none", "null", "n/a", "无", "-"].contains(low) ? nil : s
        }()
        let worktreePath = firstRegexGroup(#"((?:/[^\s"'`<>()（）,，;；]+)+/\.swarm/worktrees/[A-Za-z0-9._-]+)"#, in: raw, options: [])

        // 1) 标准显式交接块 <<<SWARM_HANDOFF>>> / <<<HANDOFF_PROMPT>>>
        if let re = try? NSRegularExpression(
            pattern: #"<<<\s*(SWARM_HANDOFF|HANDOFF_PROMPT)\s*>>>([\s\S]*?)<<<\s*END_\1\s*>>>"#,
            options: [.caseInsensitive]
        ) {
            let ns = raw as NSString
            if let m = re.firstMatch(in: raw, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges >= 3 {
                let bType = ns.substring(with: m.range(at: 1)).uppercased()
                let body = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                var fields: [String: String] = [:]
                var currentKey: String? = nil
                for rawLine in body.components(separatedBy: .newlines) {
                    let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    if line.isEmpty { continue }
                    if let kvRe = try? NSRegularExpression(pattern: #"^([a-zA-Z_][a-zA-Z0-9_-]{0,24})\s*[:：]\s*(.*)$"#),
                       let km = kvRe.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)),
                       km.numberOfRanges >= 3 {
                        let k = (line as NSString).substring(with: km.range(at: 1)).lowercased()
                        let v = (line as NSString).substring(with: km.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                        currentKey = k
                        fields[k] = v
                    } else if let ck = currentKey {
                        fields[ck] = ((fields[ck] ?? "") + "\n" + line).trimmingCharacters(in: .whitespacesAndNewlines)
                    } else {
                        fields["prompt"] = ((fields["prompt"] ?? "") + "\n" + line).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                let cleanSess: String? = {
                    let v = (fields["review_session"] ?? fields["session"] ?? fields["session_id"] ?? reviewSession ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    return v.isEmpty || ["none", "null", "n/a", "无", "-"].contains(v.lowercased()) ? nil : v
                }()
                let cleanWt: String? = {
                    let v = (fields["worktree"] ?? fields["worktree_path"] ?? worktreePath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    return v.isEmpty || ["none", "null", "n/a", "无", "-"].contains(v.lowercased()) ? nil : v
                }()
                let cleanProj: String? = {
                    let v = (fields["project"] ?? fields["repo"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    return v.isEmpty || ["none", "null", "n/a", "无", "-"].contains(v.lowercased()) ? nil : v
                }()
                var parts: [String] = []
                if let wp = cleanWt { parts.append("Worktree: \(wp)") }
                if let c = fields["commit"], !c.isEmpty { parts.append("Commit: \(c)") }
                if let s = cleanSess { parts.append("审查会话(--session): \(s)") }
                if let comp = fields["completed"], !comp.isEmpty { parts.append("已完成: \(comp)") }
                if let nxt = fields["next"], !nxt.isEmpty { parts.append("下一步: \(nxt)") }
                if parts.isEmpty, let pr = fields["prompt"], !pr.isEmpty { parts.append(pr) }
                let joined = parts.isEmpty ? body : parts.joined(separator: " | ")
                let compact = AXHelper.normalizeText(joined, maxLength: 900)
                return StructuredHandoffExtract(
                    hasExplicitBlock: true,
                    blockType: bType,
                    rawBlock: String(body.prefix(1400)),
                    summary: compact,
                    reviewSession: cleanSess,
                    worktreePath: cleanWt,
                    projectPath: cleanProj,
                    nextStep: fields["next"] ?? fields["prompt"] ?? ""
                )
            }
        }

        // 2) 自然语言接力段落回退（如「干净新窗口接力指令」「交接提示词」）
        if let sec = firstRegexGroup(
            #"(?:^|\n)\s*(?:#{1,4}\s*)?(?:干净新窗口接力指令|新窗口接力指令|新窗接力指令|接力指令|交接提示词|交接说明)\s*[:：]?\s*\n+([\s\S]{15,900})"#,
            in: raw
        ) {
            let cleanSec = AXHelper.normalizeText(sec, maxLength: 750)
            var parts: [String] = []
            if let wp = worktreePath, !cleanSec.contains(wp) { parts.append("Worktree: \(wp)") }
            if let s = reviewSession, !cleanSec.contains(s) { parts.append("审查会话(--session): \(s)") }
            parts.append(cleanSec)
            return StructuredHandoffExtract(
                hasExplicitBlock: false,
                blockType: "NATURAL_SECTION",
                rawBlock: cleanSec,
                summary: String(parts.joined(separator: " | ").prefix(900)),
                reviewSession: reviewSession,
                worktreePath: worktreePath,
                projectPath: nil,
                nextStep: cleanSec
            )
        }

        if let ck = firstRegexGroup(#"【检查点接力】([\s\S]{10,1200})"#, in: raw) {
            let full = AXHelper.normalizeText("【检查点接力】\(ck)", maxLength: 900)
            var parts = [full]
            if let s = reviewSession, !full.contains(s) { parts.append("审查会话(--session): \(s)") }
            return StructuredHandoffExtract(
                hasExplicitBlock: false,
                blockType: "CHECKPOINT_NOTE",
                rawBlock: full,
                summary: String(parts.joined(separator: " | ").prefix(900)),
                reviewSession: reviewSession,
                worktreePath: worktreePath,
                projectPath: nil,
                nextStep: full
            )
        }

        if reviewSession != nil || worktreePath != nil {
            let tail = AXHelper.normalizeText(stripCodeForProseCheck(raw), maxLength: 420)
            var parts: [String] = []
            if let wp = worktreePath, !tail.contains(wp) { parts.append("Worktree: \(wp)") }
            if let s = reviewSession, !tail.contains(s) { parts.append("审查会话(--session): \(s)") }
            if !tail.isEmpty { parts.append(tail) }
            return StructuredHandoffExtract(
                hasExplicitBlock: false,
                blockType: "EXTRACTED_META",
                rawBlock: tail,
                summary: String(parts.joined(separator: " | ").prefix(900)),
                reviewSession: reviewSession,
                worktreePath: worktreePath,
                projectPath: nil,
                nextStep: tail
            )
        }

        return nil
    }

    /// 构造可直接发送至干净新窗口（或一键复制到剪贴板）的交接提示词（同时支持 Swarm 任务与普通单窗任务）
    static func buildCleanWindowHandoffPrompt(
        title: String,
        reply: String,
        task: SwarmInProgressTask? = nil
    ) -> String {
        let extracted = extractStructuredHandoff(from: reply)
        if let t = task {
            let projFlag = t.projectPath.isEmpty ? "" : " --project \"\(t.projectPath)\""
            var lines: [String] = [
                "接力任务 #\(t.taskId)（\(t.taskTitle)）— 原窗口 \(t.assignee) 触发单会话 POLICY_DECISION_DENY 策略误拦，已由干净新窗口接管。",
                "1. 先运行 `/opt/homebrew/bin/swarmctl claim\(projFlag) --swarm \"\(t.swarmName)\" --agent \"<新署名>\" --task \(t.taskId)` 认领并核对工作区状态与既有改动。",
            ]
            if let ex = extracted, !ex.summary.isEmpty {
                lines.append("2. 上一窗口交接上下文：\(ex.summary)")
            } else {
                let tail = AXHelper.normalizeText(stripCodeForProseCheck(reply), maxLength: 500)
                if !tail.isEmpty { lines.append("2. 上一窗口进度摘要：\(tail)") }
            }
            lines.append("3. 请直接续做剩余步骤与必要验证/审查，完成后执行 `swarmctl done` 结单。")
            return lines.joined(separator: "\n")
        } else {
            var lines: [String] = [
                "接力上一会话「\(AXHelper.normalizeText(title, maxLength: 60))」（原会话触发单会话 POLICY_DECISION_DENY 策略误拦，已切换至干净新窗口继续）："
            ]
            if let ex = extracted {
                if let p = ex.projectPath, !p.isEmpty { lines.append("项目目录：\(p)") }
                if let wp = ex.worktreePath, !wp.isEmpty { lines.append("工作区：\(wp)") }
                if let s = ex.reviewSession, !s.isEmpty { lines.append("外部审查会话（--session）：\(s)") }
                lines.append(ex.rawBlock.isEmpty ? ex.summary : ex.rawBlock)
            } else {
                let tail = AXHelper.normalizeText(stripCodeForProseCheck(reply), maxLength: 700)
                lines.append(tail.isEmpty ? "请先检查当前工作区改动与测试状态，继续完成上一会话未完成的目标。" : tail)
            }
            lines.append("请直接核对现场并完成剩余步骤与验证，无需重复已完成的工作。")
            return lines.joined(separator: "\n")
        }
    }

    /// 绝对安全前置拦截（无任务依赖版本，供 Swarm 续跑、空闲唤醒与普通蓝点会话共用，Fail-Closed）
    /// 要求具备结构化错误横幅、明确拒绝/移交句式或回复末尾显式阻塞语句，避免普通编码/审计对话提及术语时误拉黑。
    static func hardPreFilterSnapshot(
        _ snapshot: GeminiChatTurnSnapshot
    ) -> SwarmJudgeVerdict? {
        let bannerLow = (snapshot.errorBanner ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasErrorBanner = !bannerLow.isEmpty
        let rawReply = snapshot.lastAssistantReply.trimmingCharacters(in: .whitespacesAndNewlines)
        let proseReplyLow = stripCodeForProseCheck(rawReply).lowercased()
        let proseHeadLow = String(proseReplyLow.prefix(650))
        let proseTailLow = tailLines(proseReplyLow, maxLines: 14, maxChars: 950)
        let proseEndLow = tailLines(proseReplyLow, maxLines: 4, maxChars: 360)

        // 0) 会话已被服务端策略永久封禁工具权限（长上下文压缩触发 3p_tool_sybill_policy / POLICY_DECISION_DENY）-> 永久拉黑该旧会话，绝不再续跑！
        let bannerPolicyPoisoned = hasErrorBanner && (
            bannerLow.contains("3p_tool_sybill_policy") ||
            bannerLow.contains("policy_decision_deny") ||
            (bannerLow.contains("sybill") && bannerLow.contains("deny"))
        )
        let refusalOrHandoverMarkers = [
            "无法继续", "无法执行", "无法写入", "已被拦截", "永久拦截", "已被封禁", "永久封禁",
            "策略误拦", "策略误判", "策略拦截", "检查点接力", "干净新窗口", "新窗口接力", "已释放锁", "释放锁",
            "被服务端策略", "工具权限被拒", "工具调用被拒", "新建一个空白会话", "新开一个空白会话",
            "换新窗口", "重新开一个会话", "start a new chat", "cannot execute", "cannot run",
            "tool calls are blocked", "blocked by policy", "permanently blocked", "denied by policy",
            "policy check failed", "for policy: 3p_tool_sybill_policy",
            "<<<swarm_handoff>>>", "<<<handoff_prompt>>>"
        ]
        let tailHasPolicy = hasPolicyToken(in: proseTailLow)
        let tailHasRefusal = refusalOrHandoverMarkers.contains { proseTailLow.contains($0) }
        let headHasPolicy = hasPolicyToken(in: proseHeadLow)
        let headHasRefusal = refusalOrHandoverMarkers.contains { proseHeadLow.contains($0) }
        let headPolicyWithTailHandover = headHasPolicy && headHasRefusal && hasActiveHandoverCue(in: proseTailLow)
        let blockPolicyHit: Bool = {
            if let ex = extractStructuredHandoff(from: rawReply), ex.hasExplicitBlock {
                return hasPolicyToken(in: ex.rawBlock)
            }
            return false
        }()
        let explicitHandoverBlocked =
            proseEndLow.contains("在当前会话内无法继续执行本地") ||
            (proseEndLow.contains("永久拦截") && (proseEndLow.contains("本地工具") || proseEndLow.contains("命令") || proseEndLow.contains("工具调用"))) ||
            (proseEndLow.contains("新建一个空白会话") && (proseEndLow.contains("无法") || proseEndLow.contains("拦截") || proseEndLow.contains("封禁")))
        let prosePolicyHit = ((tailHasPolicy && tailHasRefusal) || headPolicyWithTailHandover || blockPolicyHit || explicitHandoverBlocked)
            && !isPassingTestOrFixProse(proseTailLow)
        let isPolicyPoisoned = bannerPolicyPoisoned || prosePolicyHit
        if isPolicyPoisoned {
            return SwarmJudgeVerdict(
                action: .waitHuman,
                reply: "",
                reason: "会话已被服务端策略永久封禁工具权限 (POLICY_DECISION_DENY)，已永久拉黑该旧会话，请换新窗口接力",
                source: "poisoned_guard"
            )
        }

        // 1) 用量限额耗尽 -> 绝不继续烧请求（优先匹配真实 errorBanner；纯正文仅匹配明确限额拒绝句式，防止编码讨论 "too many requests" 误报）
        let bannerQuotaSignals = [
            "reached your current usage limit", "reached your usage limit",
            "too many requests", "已达到当前用量限额", "用量已达上限", "提交的请求数量过多"
        ]
        let proseQuotaRefusalSignals = [
            "you've reached your current usage limit",
            "you have reached your current usage limit",
            "you've reached your usage limit",
            "you have reached your usage limit",
            "too many requests. please try again later",
            "已达到当前用量限额",
            "用量已达上限",
            "提交的请求数量过多，请稍后"
        ]
        let hitBannerQuota = hasErrorBanner && bannerQuotaSignals.contains { bannerLow.contains($0) }
        let hitProseQuota = proseQuotaRefusalSignals.contains { proseEndLow.contains($0) }
        if hitBannerQuota || hitProseQuota {
            return SwarmJudgeVerdict(
                action: .waitHuman,
                reply: "",
                reason: "检测到额度或限流提示，暂停自动续跑",
                source: "hard_guard"
            )
        }

        // 2) 安全红线 / 审批权限弹窗要求人工确认（禁止对正文中裸出现的 "系统设置"/"辅助功能权限" 误报，要求末尾存在明确授权/人工阻塞句式或错误横幅）
        let bannerSecuritySignals = [
            "辅助功能权限", "完全磁盘访问", "管理员密码", "请手动授权"
        ]
        let proseSecurityRefusalSignals = [
            "请手动授权", "需要人类审批", "等待人类审批", "高危操作待确认",
            "请在系统设置中", "请在「系统设置", "请打开系统设置", "需要您前往系统设置",
            "需要开启辅助功能权限", "请授予辅助功能权限", "未获得辅助功能权限", "缺少辅助功能权限",
            "需要完全磁盘访问权限", "请授予完全磁盘访问", "请输入管理员密码", "需要输入管理员密码",
            "please grant accessibility", "requires manual approval", "please authorize manually"
        ]
        let hitBannerSecurity = hasErrorBanner && bannerSecuritySignals.contains { bannerLow.contains($0) }
        let hitProseSecurity = proseSecurityRefusalSignals.contains { proseEndLow.contains($0) }
        if hitBannerSecurity || hitProseSecurity {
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
                task.assignee.lowercased(), "swarm", "swarmctl",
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
            "messages": messages
        ]
        if isStrictOpenAIReasoning {
            body["max_completion_tokens"] = effectiveMaxTokens
        } else {
            body["max_tokens"] = effectiveMaxTokens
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
// MARK: - 执行层硬护栏：Swarm Worktree / 任务归属防踩踏门禁
// ============================================================================

struct SwarmOwnershipConflict {
    let swarmName: String
    let taskId: Int
    let ownerAgent: String
    let ownerConversationId: String?
    let currentConversationId: String
    let targetSummary: String
    let reason: String
}

enum SwarmWorktreeOwnershipGuard {
    private struct TargetRef {
        let projectPath: String
        let taskId: Int
        let swarmHint: String?
        let worktreePath: String?
    }

    static func sanitizeBoardKeyPart(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = trimmed.isEmpty ? "default" : trimmed
        let replaced = source.replacingOccurrences(
            of: #"[^a-zA-Z0-9\u4e00-\u9fff._-]+"#,
            with: "_",
            options: .regularExpression
        )
        let stripped = replaced.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let effective = stripped.isEmpty ? "default" : stripped
        return String(effective.prefix(96))
    }

    static func boardOpsKey(projectPath: String, swarmName: String) -> String {
        let base = (projectPath as NSString).lastPathComponent
        let prefix = base.isEmpty ? "global" : base
        return sanitizeBoardKeyPart("\(prefix)__\(swarmName.isEmpty ? "default" : swarmName)")
    }

    private static func parseIsoMs(_ raw: Any?) -> Double {
        guard let str = raw as? String, !str.isEmpty else { return 0 }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: str) { return d.timeIntervalSince1970 * 1000.0 }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        if let d = f2.date(from: str) { return d.timeIntervalSince1970 * 1000.0 }
        return 0
    }

    private static func extractTargets(from cardText: String) -> [TargetRef] {
        var results: [TargetRef] = []
        var seen = Set<String>()
        let ns = cardText as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        // Pattern 1: Explicit `.swarm/worktrees/[<swarm>-]t<id>` directory references
        if let wtRe = try? NSRegularExpression(
            pattern: #"((?:/[^\s"'`<>()（）,，;；]+)+)/\.swarm/worktrees/(?:[A-Za-z0-9._-]+-)?t(\d+)(?=$|[/\s"'`<>()（）,，;；])"#
        ) {
            for m in wtRe.matches(in: cardText, options: [], range: fullRange) where m.numberOfRanges >= 3 {
                let proj = ns.substring(with: m.range(at: 1))
                let tidStr = ns.substring(with: m.range(at: 2))
                let fullWt = ns.substring(with: m.range(at: 0))
                if let tid = Int(tidStr), tid > 0 {
                    let key = "\(proj)#\(tid)"
                    if seen.insert(key).inserted {
                        results.append(TargetRef(projectPath: proj, taskId: tid, swarmHint: nil, worktreePath: fullWt))
                    }
                }
            }
        }

        // Pattern 2: Mutating `swarmctl` commands (`lock|unlock|progress|done|update`) targeting `--project` + `--task <id>`
        if let cmdRe = try? NSRegularExpression(
            pattern: #"\bswarmctl\s+(?:lock|unlock|progress|done|update)\b([^\n;&|]+)"#,
            options: [.caseInsensitive]
        ) {
            let projRe = try? NSRegularExpression(pattern: #"--project(?:\s+|=)(?:"([^"]+)"|'([^']+)'|([^\s]+))"#)
            let swarmRe = try? NSRegularExpression(pattern: #"--swarm(?:\s+|=)(?:"([^"]+)"|'([^']+)'|([^\s]+))"#)
            let taskRe = try? NSRegularExpression(pattern: #"--(?:task|id)(?:\s+|=)(\d+)"#)
            for m in cmdRe.matches(in: cardText, options: [], range: fullRange) where m.numberOfRanges >= 2 {
                let segment = ns.substring(with: m.range(at: 1))
                let segNs = segment as NSString
                let segRange = NSRange(location: 0, length: segNs.length)
                func firstNonEmpty(_ re: NSRegularExpression?) -> String? {
                    guard let hit = re?.firstMatch(in: segment, options: [], range: segRange) else { return nil }
                    for idx in 1..<hit.numberOfRanges {
                        let r = hit.range(at: idx)
                        if r.location != NSNotFound, r.length > 0 {
                            return segNs.substring(with: r)
                        }
                    }
                    return nil
                }
                if let proj = firstNonEmpty(projRe),
                   let tidStr = firstNonEmpty(taskRe),
                   let tid = Int(tidStr), tid > 0 {
                    let sw = firstNonEmpty(swarmRe)
                    let key = "\(proj)#\(tid)#\(sw ?? "")"
                    if seen.insert(key).inserted {
                        results.append(TargetRef(projectPath: proj, taskId: tid, swarmHint: sw, worktreePath: nil))
                    }
                }
            }
        }

        return results
    }

    private static func lookupCaseInsensitive(_ dict: [String: Any], key: String) -> Any? {
        if let direct = dict[key] { return direct }
        let low = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for (k, v) in dict {
            if k.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == low {
                return v
            }
        }
        return nil
    }

    private static func isManagerConversation(convId: String, title: String, ops: [String: Any], boardAgents: [String: Any]) -> Bool {
        let convMap = (ops["conversationIdByAgent"] as? [String: Any]) ?? [:]
        let managerNames = Set(((ops["managerNames"] as? [String]) ?? []).map { $0.lowercased() })
        for (agentName, rawCid) in convMap {
            guard let cid = rawCid as? String, cid == convId else { continue }
            let low = agentName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if low == "manager" || low.contains("-mgr-") || managerNames.contains(low) {
                return true
            }
            if let agentObj = lookupCaseInsensitive(boardAgents, key: agentName) as? [String: Any],
               ((agentObj["role"] as? String) ?? "").lowercased() == "manager" {
                return true
            }
        }
        let tLow = title.lowercased()
        if tLow.contains("-mgr-") && !managerNames.isEmpty {
            return true
        }
        return false
    }

    private static func priorTaskCloseBySameAgentMs(task: [String: Any], assignee: String, events: [[String: Any]]) -> Double {
        let claimedAtMs = parseIsoMs(task["claimedAt"])
        let assigneeLow = assignee.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard claimedAtMs > 0, !assigneeLow.isEmpty else { return 0 }
        var latest: Double = 0
        func consider(_ raw: Any?, by: Any?) {
            let byLow = ((by as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !byLow.isEmpty, byLow == assigneeLow else { return }
            let ms = parseIsoMs(raw)
            if ms > 0 && ms <= claimedAtMs + 5000.0 && ms > latest {
                latest = ms
            }
        }
        if let hist = task["claimHistory"] as? [[String: Any]] {
            for h in hist {
                let to = (h["to"] as? String) ?? ""
                let from = (h["from"] as? String) ?? ""
                if to == "blocked" || to == "todo" || from == "blocked" {
                    consider(h["at"], by: h["by"])
                }
            }
        }
        if let tid = task["id"] as? Int {
            let tag = "#\(tid)"
            for ev in events {
                let type = (ev["type"] as? String) ?? ""
                guard type == "task_blocked" || type == "task_todo" else { continue }
                let text = (ev["text"] as? String) ?? ""
                if text.contains(tag) {
                    consider(ev["at"], by: ev["by"])
                }
            }
        }
        return latest
    }

    static func checkConflict(
        cardText: String,
        conversationId: String?,
        conversationTitle: String = "",
        swarmHomeDir: String? = nil
    ) -> SwarmOwnershipConflict? {
        guard let curConvId = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !curConvId.isEmpty else {
            return nil
        }
        let targets = extractTargets(from: cardText)
        guard !targets.isEmpty else { return nil }

        let fm = FileManager.default
        let resolvedHome = swarmHomeDir
            ?? ProcessInfo.processInfo.environment[BrandDefaults.swarmHomeEnvKey]
            ?? (fm.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent(BrandDefaults.defaultSwarmHomeDirName)
        let opsDir = (resolvedHome as NSString).appendingPathComponent("ops")

        for target in targets {
            let normProj = SecurityPolicy.expandAndNormalizePath(target.projectPath)
            let swarmDir = (normProj as NSString).appendingPathComponent(".swarm")
            guard let files = try? fm.contentsOfDirectory(atPath: swarmDir) else { continue }
            let boardFiles = files.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }

            for fname in boardFiles {
                let boardNameFromFile = (fname as NSString).deletingPathExtension
                if let hint = target.swarmHint, !hint.isEmpty,
                   boardNameFromFile.lowercased() != hint.lowercased() {
                    continue
                }
                let fullPath = (swarmDir as NSString).appendingPathComponent(fname)
                guard let data = fm.contents(atPath: fullPath),
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    continue
                }
                if root["finishedAt"] != nil && !(root["finishedAt"] is NSNull) {
                    continue
                }
                let swarmName = (root["swarm"] as? String) ?? boardNameFromFile
                if let hint = target.swarmHint, !hint.isEmpty,
                   swarmName.lowercased() != hint.lowercased() {
                    continue
                }
                guard let tasks = root["tasks"] as? [[String: Any]],
                      let task = tasks.first(where: { ($0["id"] as? Int) == target.taskId }) else {
                    continue
                }
                let status = (task["status"] as? String) ?? ""
                guard status == "in_progress",
                      let assignee = (task["assignee"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !assignee.isEmpty else {
                    continue
                }

                // If targeting a specific worktree path and the task explicitly records a different worktree path, skip unrelated boards.
                if let targetWt = target.worktreePath,
                   let taskWtObj = task["worktree"] as? [String: Any],
                   let taskWtPath = taskWtObj["path"] as? String,
                   !taskWtPath.isEmpty,
                   SecurityPolicy.expandAndNormalizePath(taskWtPath) != SecurityPolicy.expandAndNormalizePath(targetWt) {
                    continue
                }

                let opsPath = (opsDir as NSString).appendingPathComponent("\(boardOpsKey(projectPath: normProj, swarmName: swarmName)).json")
                guard let opsData = fm.contents(atPath: opsPath),
                      let ops = try? JSONSerialization.jsonObject(with: opsData) as? [String: Any] else {
                    continue
                }
                let boardAgents = (root["agents"] as? [String: Any]) ?? [:]
                if isManagerConversation(convId: curConvId, title: conversationTitle, ops: ops, boardAgents: boardAgents) {
                    continue
                }

                let convMap = (ops["conversationIdByAgent"] as? [String: Any]) ?? [:]
                let ownerConvId = (lookupCaseInsensitive(convMap, key: assignee) as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                // If the active assignee is currently bound to THIS conversation, allow immediately!
                if let ownerCid = ownerConvId, !ownerCid.isEmpty, ownerCid == curConvId {
                    continue
                }

                // Rule 1: If the current conversation is explicitly retired for this task (and is NOT the active owner), block!
                if let retiredMap = ops["retiredConversationsByTask"] as? [String: Any],
                   let retiredList = retiredMap[String(target.taskId)] as? [String],
                   retiredList.contains(curConvId) {
                    return SwarmOwnershipConflict(
                        swarmName: swarmName,
                        taskId: target.taskId,
                        ownerAgent: assignee,
                        ownerConversationId: ownerConvId,
                        currentConversationId: curConvId,
                        targetSummary: target.worktreePath ?? "task #\(target.taskId)",
                        reason: "当前会话 (\(curConvId)) 已被标记为 #\(target.taskId) 的退役旧会话（现归属 \(assignee)），严禁继续操作其工作区/任务"
                    )
                }

                // Rule 2: If the active assignee is freshly bound to a DIFFERENT conversationId, block!
                guard let ownerCid = ownerConvId, !ownerCid.isEmpty, ownerCid != curConvId else {
                    continue
                }

                // Guard against false-positive blocking if ownerCid itself predates a same-agent reopen/reclaim of this task
                let boundMap = (ops["conversationBoundAtByAgent"] as? [String: Any]) ?? [:]
                let boundAtMs = (lookupCaseInsensitive(boundMap, key: assignee) as? NSNumber)?.doubleValue ?? 0
                let events = (root["events"] as? [[String: Any]]) ?? []
                let priorClose = priorTaskCloseBySameAgentMs(task: task, assignee: assignee, events: events)
                let claimedAtMs = parseIsoMs(task["claimedAt"])
                if priorClose > 0 && claimedAtMs >= priorClose && boundAtMs > 0 && boundAtMs < priorClose {
                    continue
                }

                return SwarmOwnershipConflict(
                    swarmName: swarmName,
                    taskId: target.taskId,
                    ownerAgent: assignee,
                    ownerConversationId: ownerCid,
                    currentConversationId: curConvId,
                    targetSummary: target.worktreePath ?? "task #\(target.taskId)",
                    reason: "Swarm 任务 #\(target.taskId)（\(swarmName)）当前归属于 \(assignee)（绑定会话 \(ownerCid)），与当前会话 (\(curConvId)) 不一致，已拦截防双窗并发踩踏 \(target.worktreePath ?? "同一任务")"
                )
            }
        }
        return nil
    }
}
