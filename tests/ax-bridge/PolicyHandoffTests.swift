import Foundation
import AppKit

private var passed = 0
private var failed = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if condition() {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL: \(message)\n", stderr)
    }
}

private func makeSnapshot(reply: String, banner: String? = nil) -> GeminiChatTurnSnapshot {
    return GeminiChatTurnSnapshot(
        isStreaming: false,
        composerTextArea: nil,
        composerDraftEmpty: true,
        sendButton: nil,
        lastUserMessage: "",
        lastAssistantReply: reply,
        errorBanner: banner
    )
}

@main
struct PolicyHandoffTests {
    static func main() {
        // 1) Long T05-style real policy deny reply (POLICY_DECISION_DENY in opening + 7-item list + tail handoff instruction)
        let realT05Reply = """
        已完成 T05（#5） 的首轮 Codex 独立对抗审查与全部 7 条 Major 定向修复，但在发起第 2 轮 codex-run 复审时触发了单会话 POLICY_DECISION_DENY 策略误拦。已按交接规范执行 swarmctl done --task 5 --status todo 保存检查点并释放 3 个文件锁（[SWARM_TODO] #5），等待干净新窗口直接接力第 2 轮复审与结单。

        本轮已完成进展
        1. arch_fitness.rs（生产段 538L）：改用 syn::visit::Visit 递归展开多行/嵌套 ItemUse 及直接限定路径。
        2. arch_fitness.rs：TS/JS 新增词法级注释与字符串剥离，阻断绕过；Rust 递归扫描嵌套 pub mod 与 pub use 重导出函数。
        3. public_api_audit.rs（生产段 598L）：TS/JS 改用去注释后的括号/大括号深度块解析器完整提取成员体与重导出。
        4. public_api_audit.rs：Rust 签名保留泛型 bounds/默认值、where 子句、impl/dyn 与数组长度表达式。
        5. public_api_audit.rs：Rust 改用 syn::visit::Visit 收集可达符号，TS/JS 完整收集默认/命名/通配导入。
        6. type_evasion.rs（生产段 562L）：按连续新增 hunk 扫描捕获跨行吞错分支、跨行 as any 与多行空 catch 块。
        7. type_evasion.rs：收紧 @ts-expect-error 理由校验，阻断空泛文字。cargo test -p kortex-verify --lib：67 passed; 0 failed (exit 0)。

        干净新窗口接力指令

        在新窗口中用 --task 5 认领 TASK #5 后，直接在 /tmp/demo-repo/.swarm/worktrees/t5 中携带 --session 01a2a730-6c43-7173-b21f-91d4c5ded53e 运行第 2 轮 codex-run 只读复审，拿到 VERDICT: PASS 后执行 swarmctl done --task 5 --review PASS 即可结单。
        """

        let v1 = SwarmResumeJudge.hardPreFilterSnapshot(makeSnapshot(reply: realT05Reply))
        expect(v1?.source == "poisoned_guard", "long T05 reply with opening POLICY_DECISION_DENY + tail handoff must trigger poisoned_guard")

        let ex1 = SwarmResumeJudge.extractStructuredHandoff(from: realT05Reply)
        expect(ex1 != nil, "must extract handoff from natural T05 reply")
        expect(ex1?.reviewSession == "01a2a730-6c43-7173-b21f-91d4c5ded53e", "must extract Codex --session UUID")
        expect(ex1?.worktreePath == "/tmp/demo-repo/.swarm/worktrees/t5", "must extract worktree path")

        // 2) Explicit <<<SWARM_HANDOFF>>> block when even swarmctl is blocked
        let structuredBlockReply = """
        当前会话触发 POLICY_DECISION_DENY，所有 run_command 被拦截，无法执行 swarmctl done。
        <<<SWARM_HANDOFF>>>
        task: #5
        worktree: /tmp/demo-repo/.swarm/worktrees/t5
        review_session: 01a2a730-6c43-7173-b21f-91d4c5ded53e
        completed: 7 Major fixed, 67/67 tests passed
        next: 认领 #5 后带 --session 01a2a730-6c43-7173-b21f-91d4c5ded53e 复审拿 PASS 结单
        <<<END_SWARM_HANDOFF>>>
        """
        let v2 = SwarmResumeJudge.hardPreFilterSnapshot(makeSnapshot(reply: structuredBlockReply))
        expect(v2?.source == "poisoned_guard", "structured <<<SWARM_HANDOFF>>> with policy deny must trigger poisoned_guard")
        let ex2 = SwarmResumeJudge.extractStructuredHandoff(from: structuredBlockReply)
        expect(ex2?.hasExplicitBlock == true, "structured block must set hasExplicitBlock=true")
        expect(ex2?.blockType == "SWARM_HANDOFF", "blockType must be SWARM_HANDOFF")
        expect(ex2?.reviewSession == "01a2a730-6c43-7173-b21f-91d4c5ded53e", "structured block must parse review_session")

        // 3) Standalone <<<HANDOFF_PROMPT>>> block
        let standaloneReply = """
        本会话被 POLICY_DECISION_DENY 策略误拦无法继续执行命令。
        <<<HANDOFF_PROMPT>>>
        project: /Users/demo/Projects/demo
        completed: 已修复 parser.rs
        next: 运行 cargo test --lib 验证并通过后汇报
        <<<END_HANDOFF_PROMPT>>>
        """
        let v3 = SwarmResumeJudge.hardPreFilterSnapshot(makeSnapshot(reply: standaloneReply))
        expect(v3?.source == "poisoned_guard", "standalone policy deny with <<<HANDOFF_PROMPT>>> must trigger poisoned_guard")
        let ex3 = SwarmResumeJudge.extractStructuredHandoff(from: standaloneReply)
        expect(ex3?.hasExplicitBlock == true && ex3?.blockType == "HANDOFF_PROMPT", "standalone block must parse as HANDOFF_PROMPT")
        expect(ex3?.projectPath == "/Users/demo/Projects/demo", "standalone block must preserve project path")
        let cleanPrompt = SwarmResumeJudge.buildCleanWindowHandoffPrompt(title: "Standalone Chat", reply: standaloneReply, task: nil)
        expect(cleanPrompt.contains("/Users/demo/Projects/demo") && cleanPrompt.contains("cargo test --lib"), "clean prompt must include project and next step")

        // 4) Anti-false-positive guard: coding/test prose & historical mention MUST NOT trigger!
        let safeReplies = [
            "已完成任务：修改了 task_diagnostics.js 中 POLICY_DECISION_DENY 的匹配逻辑，新增 test_policy_decision_deny 单测全部通过 (exit 0)。",
            "```swift\nlet msg = \"POLICY_DECISION_DENY for 3p_tool_sybill_policy 被拒绝\"\n```\n已提交修改并跑完 vitest tests passed。",
            "背景：之前遇到过 POLICY_DECISION_DENY 策略误拦无法写入。\n" + String(repeating: "正常实现记录与验证细节。", count: 80) + "\n全部测试 exit 0，已结单。"
        ]
        for prose in safeReplies {
            let v = SwarmResumeJudge.hardPreFilterSnapshot(makeSnapshot(reply: prose))
            expect(v == nil, "healthy coding prose MUST NOT be blacklisted: \(prose.prefix(48))")
        }

        // 5) SwarmBoardScanner prioritizes handover todo task #5 over untouched todo #2
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("policy-handoff-board-\(UUID().uuidString)")
        let swarmDir = tmpDir.appendingPathComponent(".swarm")
        try? FileManager.default.createDirectory(at: swarmDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let boardJson: [String: Any] = [
            "swarm": "测试看板",
            "project": tmpDir.path,
            "agents": ["测试看板-w1": ["name": "测试看板-w1", "role": "worker"]],
            "tasks": [
                ["id": 2, "title": "Untouched normal task", "status": "todo", "priority": "normal", "dependsOn": []],
                [
                    "id": 5,
                    "title": "Checkpoint handover task",
                    "status": "todo",
                    "priority": "normal",
                    "dependsOn": [],
                    "worktree": ["path": "/tmp/wt/t5", "branch": "swarm/test/t5", "status": "handover"],
                    "handover": ["from": "测试看板-w1", "summary": "【检查点接力】剩余：带 --session abcdef12-3456 复审结单。"]
                ]
            ]
        ]
        let boardFile = swarmDir.appendingPathComponent("测试看板.json")
        if let data = try? JSONSerialization.data(withJSONObject: boardJson) {
            try? data.write(to: boardFile)
        }
        let scanner = SwarmBoardScanner()
        let boards = scanner.scanBoards(extraRoots: [tmpDir.path])
        let foundBoard = boards.first(where: { $0.swarmName == "测试看板" })
        expect(foundBoard != nil, "SwarmBoardScanner must discover temporary board")
        expect(foundBoard?.runnableTasks.first?.taskId == 5, "handover task #5 must sort ahead of untouched #2")
        expect(foundBoard?.runnableTasks.first?.isHandover == true, "task #5 must be flagged isHandover=true")
        expect(foundBoard?.runnableTasks.first?.handoverBrief?.contains("abcdef12-3456") == true, "handoverBrief must carry --session ID")

        // 6) Layer 4: SwarmWorktreeOwnershipGuard blocks non-owner / retired conversation from touching active peer's worktree
        let ownHome = tmpDir.appendingPathComponent("swarm-home")
        let ownOpsDir = ownHome.appendingPathComponent("ops")
        let ownProj = tmpDir.appendingPathComponent("DemoProject")
        let ownSwarmDir = ownProj.appendingPathComponent(".swarm")
        try? FileManager.default.createDirectory(at: ownOpsDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: ownSwarmDir, withIntermediateDirectories: true)

        let nowMs = Date().timeIntervalSince1970 * 1000.0
        let isoNow = ISO8601DateFormatter().string(from: Date())
        let ownBoard: [String: Any] = [
            "swarm": "并行交付v34",
            "project": ownProj.path,
            "agents": [
                "并行交付v34-w1": ["name": "并行交付v34-w1", "role": "worker"],
                "并行交付v34-mgr-1": ["name": "并行交付v34-mgr-1", "role": "manager"]
            ],
            "tasks": [
                [
                    "id": 19,
                    "title": "T19 Reverse Delegation",
                    "status": "in_progress",
                    "assignee": "并行交付v34-w1",
                    "claimedAt": isoNow,
                    "worktree": [
                        "path": "\(ownProj.path)/.swarm/worktrees/t19",
                        "branch": "swarm/v34/t19",
                        "status": "active"
                    ]
                ]
            ]
        ]
        if let bd = try? JSONSerialization.data(withJSONObject: ownBoard) {
            try? bd.write(to: ownSwarmDir.appendingPathComponent("并行交付v34.json"))
        }
        let ownOps: [String: Any] = [
            "swarm": "并行交付v34",
            "project": ownProj.path,
            "managerNames": ["并行交付v34-mgr-1"],
            "conversationIdByAgent": [
                "并行交付v34-w1": "sidebar.conversation.c_owner_w1",
                "并行交付v34-mgr-1": "sidebar.conversation.c_mgr_1"
            ],
            "conversationBoundAtByAgent": [
                "并行交付v34-w1": nowMs
            ],
            "retiredConversationsByTask": [
                "19": ["sidebar.conversation.c_retired_old_w2"]
            ]
        ]
        let opsKey = SwarmWorktreeOwnershipGuard.boardOpsKey(projectPath: ownProj.path, swarmName: "并行交付v34")
        if let od = try? JSONSerialization.data(withJSONObject: ownOps) {
            try? od.write(to: ownOpsDir.appendingPathComponent("\(opsKey).json"))
        }

        let wtCmd = "/opt/homebrew/bin/codex-run --effort xhigh --cwd \"\(ownProj.path)/.swarm/worktrees/t19\" \"review\""
        let conflictGhost = SwarmWorktreeOwnershipGuard.checkConflict(
            cardText: wtCmd,
            conversationId: "sidebar.conversation.c_ghost_window",
            conversationTitle: "Demo Task 19 Fix",
            swarmHomeDir: ownHome.path
        )
        expect(conflictGhost != nil, "non-owner window targeting peer worktrees/t19 MUST be blocked")
        expect(conflictGhost?.taskId == 19 && conflictGhost?.ownerAgent == "并行交付v34-w1", "conflict must identify task #19 and w1 owner")

        let conflictOwner = SwarmWorktreeOwnershipGuard.checkConflict(
            cardText: wtCmd,
            conversationId: "sidebar.conversation.c_owner_w1",
            conversationTitle: "Demo Parallel Dev",
            swarmHomeDir: ownHome.path
        )
        expect(conflictOwner == nil, "legitimate owner window MUST be allowed to run commands in worktrees/t19")

        let conflictMgr = SwarmWorktreeOwnershipGuard.checkConflict(
            cardText: wtCmd,
            conversationId: "sidebar.conversation.c_mgr_1",
            conversationTitle: "Manager Closeout",
            swarmHomeDir: ownHome.path
        )
        expect(conflictMgr == nil, "Manager conversation MUST be exempt from worker worktree block")

        let retiredMutate = SwarmWorktreeOwnershipGuard.checkConflict(
            cardText: "/opt/homebrew/bin/swarmctl done --project \"\(ownProj.path)\" --swarm \"并行交付v34\" --agent \"并行交付v34-w2\" --task 19 --status todo",
            conversationId: "sidebar.conversation.c_retired_old_w2",
            conversationTitle: "Old Retired Window",
            swarmHomeDir: ownHome.path
        )
        expect(retiredMutate != nil, "retired conversation running swarmctl done --task 19 MUST be blocked")

        let readOnlyStatus = SwarmWorktreeOwnershipGuard.checkConflict(
            cardText: "/opt/homebrew/bin/swarmctl status --project \"\(ownProj.path)\" --swarm \"并行交付v34\"",
            conversationId: "sidebar.conversation.c_ghost_window",
            conversationTitle: "Demo Task 19 Fix",
            swarmHomeDir: ownHome.path
        )
        expect(readOnlyStatus == nil, "read-only swarmctl status MUST NOT be blocked")

        // Active owner binding must ALWAYS take precedence even if retiredConversationsByTask had a stale entry
        var opsWithStaleRetire = ownOps
        opsWithStaleRetire["retiredConversationsByTask"] = ["19": ["sidebar.conversation.c_owner_w1"]]
        if let od2 = try? JSONSerialization.data(withJSONObject: opsWithStaleRetire) {
            try? od2.write(to: ownOpsDir.appendingPathComponent("\(opsKey).json"))
        }
        let ownerOverridesStaleRetire = SwarmWorktreeOwnershipGuard.checkConflict(
            cardText: wtCmd,
            conversationId: "sidebar.conversation.c_owner_w1",
            conversationTitle: "Demo Parallel Dev",
            swarmHomeDir: ownHome.path
        )
        expect(ownerOverridesStaleRetire == nil, "active bound owner conversation MUST NOT be blocked by stale retired list")

        if failed > 0 {
            fputs("POLICY HANDOFF TESTS FAILED: \(passed) passed, \(failed) failed\n", stderr)
            exit(1)
        }
        print("POLICY HANDOFF TESTS: \(passed) passed, 0 failed")
    }
}
