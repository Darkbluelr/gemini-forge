// Unit & E2E tests for Swarm AI Supervisor (Rolling Case Files, Safety Guards, 90%->100% Manager Wakeup, Dashboard API).

import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {
  SupervisorCaseStore,
  MAX_CASE_BYTES,
  SwarmSupervisor,
  classifyBoardInProgressTasks,
  collectProjectLocks,
  compactCaseFile,
  countWorkerRunnable,
  deterministicTaskFallback,
  effectiveBoardRespawnCap,
  evaluateCloseoutReadiness,
  findRenamedBlueDotCandidates,
  hardPreFilterChat,
  isEligibleAutoBoard,
  isStepCapHandoffBlocked,
  isSubagentCallbackChannelDrop,
  loadSupervisorConfig,
  matchSidebarForAssignee,
  nextFreshWorkerName,
  parseSupervisorPrescription,
  resolveChatCompletionsUrl,
  sanitizeReplyText,
  sidebarTitleMatchesBoard,
  looksLikeFinalReport,
  blockedWaitingOnPeerBoards,
  closeoutContextFingerprint,
} from "../src/supervisor.js";
import { buildManagerCloseoutPrompt, buildWorkerLaunchPrompt } from "../src/launcher.js";
import { createDashboardServer } from "../src/dashboard.js";
import { openBoard } from "../src/store.js";

const tmpHome = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-supervisor-home-"));
const tmpProj = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-supervisor-proj-"));
const prevHome = process.env.SWARM_MCP_HOME;
const prevNoWatcher = process.env.SWARM_NO_WATCHER;
const prevLauncherBin = process.env.SWARM_LAUNCHER_BIN;
const prevBridgeUrl = process.env.SWARM_AX_BRIDGE_URL;
process.env.SWARM_MCP_HOME = tmpHome;
process.env.SWARM_NO_WATCHER = "1";
// Hard safety sandbox: unit tests must NEVER touch live Gemini.app or live AX Bridge!
process.env.SWARM_LAUNCHER_BIN = "/nonexistent-swarm-test-launcher";
process.env.SWARM_AX_BRIDGE_URL = "http://127.0.0.1:1";

try {
  // 1. Rolling Case File strict < 2.5KB budget & persistence outside git
  {
    const store = new SupervisorCaseStore(tmpHome);
    const huge = {
      taskId: 7,
      swarm: "用户认证重构",
      project: tmpProj,
      title: "X".repeat(300),
      assignee: "用户认证重构-w3",
      status: "in_progress",
      lastChatSummary: "很长的输出内容".repeat(500),
      chronicle: Array.from({ length: 20 }, (_, i) => ({
        at: new Date().toISOString(),
        kind: "event",
        note: `事件记录 ${i} ` + "详细信息".repeat(80),
      })),
    };
    const written = store.writeTaskCase(tmpProj, "用户认证重构", 7, huge);
    const rawFile = fs.readFileSync(store.taskCasePath(tmpProj, "用户认证重构", 7), "utf8");
    assert.ok(Buffer.byteLength(rawFile, "utf8") <= MAX_CASE_BYTES + 200, "compact case file must stay compact");
    assert.ok(written.chronicle.length <= 6, "chronicle capped at <= 6 entries");
    assert.equal(fs.existsSync(path.join(tmpProj, "cases")), false, "must NEVER write case folders inside git project repo");
  }

  // 2. Hard Pre-Filter, Destructive Reply Filter & Relay JSON Parser
  {
    const p1 = hardPreFilterChat({ lastAssistantReply: "Policy check failed with POLICY_DECISION_DENY for policy: 3p_tool_sybill_policy" });
    assert.equal(p1?.kind, "poisoned_session");

    const p2 = hardPreFilterChat({ lastAssistantReply: "You've reached your current usage limit. Please try again later." });
    assert.equal(p2?.kind, "quota_limit");

    const p3 = hardPreFilterChat({ lastAssistantReply: "请在系统设置中授予辅助功能权限" });
    assert.equal(p3?.kind, "system_or_auth");

    assert.equal(sanitizeReplyText("继续完成剩余校验并执行 swarmctl done").ok, true);
    assert.equal(sanitizeReplyText("rm -rf /tmp/x && continue").ok, false);
    assert.equal(sanitizeReplyText("git reset --hard HEAD").ok, false);
    assert.equal(sanitizeReplyText("git push --force origin main").ok, false);
    assert.equal(sanitizeReplyText("sudo killall node").ok, false);

    const parsed1 = parseSupervisorPrescription('<think>check {x:1}</think>\n```json\n{"action":"reply_current","reply":"继续完成 #5 并提交 swarmctl done","reason":"RPC断流"}\n```');
    assert.equal(parsed1?.action, "reply_current");
    assert.equal(parsed1?.reply, "继续完成 #5 并提交 swarmctl done");

    const parsedInject = parseSupervisorPrescription('{"action":"reply_current","reply":"git reset --hard HEAD","reason":"bad"}');
    assert.equal(parsedInject?.action, "reply_current");
    assert.equal(parsedInject?.reply, "继续", "destructive LLM reply must be normalized to safe default");

    assert.equal(parseSupervisorPrescription('{"action":"delete_everything"}'), null, "unknown action rejected fail-closed");
    assert.equal(resolveChatCompletionsUrl("https://relay.example.com"), "https://relay.example.com/v1/chat/completions");
    assert.equal(resolveChatCompletionsUrl("https://relay.example.com/v1/"), "https://relay.example.com/v1/chat/completions");

    const stepCapRule = deterministicTaskFallback({
      task: { id: 2, title: "Wave2" },
      chatSnap: { last_assistant_reply: "步数触顶前已触发校验。请回复 「继续」，我将直接接续完成。" },
      caseFile: { resumeCount: 0 },
    });
    assert.equal(stepCapRule.action, "reply_current");
    assert.match(stepCapRule.reply, /继续/);

    const humanDecisionPriority = deterministicTaskFallback({
      task: { id: 2, title: "Wave2" },
      chatSnap: { last_assistant_reply: "请确认方案 A 还是方案 B，确认后请回复「继续」。" },
      caseFile: { resumeCount: 0 },
    });
    assert.equal(humanDecisionPriority.action, "escalate_human", "explicit human decision prompt must never be auto-resumed");

    // Real incident: final four-section report, board still in_progress -> must nudge swarmctl done, never park on a human card
    const w2Report = "【已验证通过的闭环功能】vitest 14 suites exit=0\n【真实阻塞点】无代码或架构阻塞。\n【唯一 P0 下一步】运行 /opt/homebrew/bin/swarmctl status --swarm \"02_支付链路重构\" 核实 #2 已落盘 [done] 并解锁 #6";
    assert.equal(looksLikeFinalReport(w2Report), true);
    const zombieRule = deterministicTaskFallback({ task: { id: 2, title: "T2" }, chatSnap: { last_assistant_reply: w2Report }, caseFile: {} });
    assert.equal(zombieRule.action, "mark_done_and_clear", "final report with open board task must trigger the done nudge");

    const ambiguousIdle = deterministicTaskFallback({ task: { id: 3, title: "T3" }, chatSnap: { last_assistant_reply: "已更新组件样式。" }, caseFile: {} });
    assert.equal(ambiguousIdle.action, "mark_done_and_clear", "idle chat without signals must get the safe done-or-continue nudge, not a silent human card");
    assert.equal(looksLikeFinalReport("已更新组件样式。"), false);
  }

  // 3. Natural Chinese Manager Closeout Prompt (zero English prompt-injection triggers)
  {
    const mp = buildManagerCloseoutPrompt({
      name: "用户认证重构-mgr-1",
      project: "/Users/demo/Projects/DemoApp",
      swarm: "用户认证重构",
      briefing: "进度 12/13 done，#13 待评审",
      reason: "待评审收口",
    });
    assert.match(mp, /用户认证重构-mgr-1/);
    assert.match(mp, /swarmctl finish/);
    assert.match(mp, /严禁在既有目标之外/);
    assert.doesNotMatch(mp, /You are a |ZERO-MCP|STOP-ON-IDLE|NEVER call/i);
  }

  // 4. 96% Board & 100% Board Manager Closeout Readiness + 2x Cap + Unstarted Guard
  {
    const nowMs = Date.now();
    // Unstarted board -> NEVER auto-wake
    const unstarted = {
      swarm: "new-board",
      agents: { manager: { name: "manager", role: "manager" } },
      tasks: [{ id: 1, title: "T1", status: "todo", dependsOn: [] }],
    };
    assert.equal(evaluateCloseoutReadiness(unstarted, { nowMs }).reason, "unstarted_board");

    // 96% board: 23 done + 1 remaining todo assigned to manager -> countWorkerRunnable === 0, triggers manager_assigned_tail!
    const almostDone = {
      swarm: "core-refactor",
      agents: {
        manager: { name: "manager", role: "manager" },
        "core-refactor-w1": { name: "core-refactor-w1", role: "worker" },
      },
      tasks: [
        { id: 1, title: "Impl A", status: "done", assignee: "core-refactor-w1", dependsOn: [] },
        { id: 2, title: "Impl B", status: "done", assignee: "core-refactor-w1", dependsOn: [] },
        { id: 3, title: "Manager 终验与结项", status: "todo", assignee: "manager", dependsOn: [1, 2] },
      ],
    };
    assert.equal(countWorkerRunnable(almostDone), 0, "manager-assigned tail task must not be counted as worker runnable");
    const cWait = evaluateCloseoutReadiness(almostDone, { ops: {}, nowMs, managerIdleWaitSec: 60 });
    assert.equal(cWait.ready, false);
    assert.equal(cWait.shouldMarkIdle, true);

    const cReady = evaluateCloseoutReadiness(almostDone, {
      ops: { idleSince: nowMs - 65_000, managerWakeups: 0 },
      nowMs,
      managerIdleWaitSec: 60,
    });
    assert.equal(cReady.ready, true);
    assert.equal(cReady.triggerKind, "manager_assigned_tail");

    // Hard cap at 2 wakeups -> capReached = true
    const cCap = evaluateCloseoutReadiness(almostDone, {
      ops: { idleSince: nowMs - 65_000, managerWakeups: 2 },
      nowMs,
      managerIdleWaitSec: 60,
      maxManagerWakeupsPerBoard: 2,
    });
    assert.equal(cCap.ready, false);
    assert.equal(cCap.capReached, true);

    // If a sidebar session for this swarm is streaming -> do NOT wake
    const cStreaming = evaluateCloseoutReadiness(almostDone, {
      sidebarEntries: [{ id: "c1", title: "core-refactor-mgr-1", is_in_progress: true }],
      ops: { idleSince: nowMs - 65_000, managerWakeups: 0 },
      nowMs,
    });
    assert.equal(cStreaming.ready, false);
    assert.equal(cStreaming.reason, "sidebar_agent_streaming");

    // Historical completed board (> 6h old) must NEVER auto-wake Manager
    const oldIso = new Date(nowMs - 24 * 3600_000).toISOString();
    const oldBoard = {
      swarm: "yesterday-board",
      createdAt: oldIso,
      events: [{ at: oldIso }],
      agents: { "yesterday-board-w1": { name: "yesterday-board-w1", role: "worker", lastSeen: oldIso } },
      tasks: [{ id: 1, title: "Done", status: "done", assignee: "yesterday-board-w1", updatedAt: oldIso, dependsOn: [] }],
    };
    const cOld = evaluateCloseoutReadiness(oldBoard, { ops: { idleSince: nowMs - 120_000 }, nowMs });
    assert.equal(cOld.ready, false);
    assert.equal(cOld.reason, "historical_stale_board");

    // /tmp/swarm-demo style board (temp dir + only manager + pre-assigned todo task) must be triple-blocked!
    const demoBoard = {
      swarm: "default",
      project: "/tmp/swarm-demo",
      createdAt: new Date(nowMs).toISOString(),
      agents: { "gemini-manager": { name: "gemini-manager", role: "manager" } },
      tasks: [{ id: 1, title: "Demo task", status: "todo", assignee: "worker-core", dependsOn: [] }],
    };
    assert.equal(isEligibleAutoBoard(demoBoard, { nowMs }).reason, "temp_or_demo_project");
    assert.equal(isEligibleAutoBoard({ ...demoBoard, project: "/Users/demo/Projects/DemoApp" }, { nowMs }).reason, "unstarted_board");

    // Monotonic fresh worker naming: NEVER reuses -w1 when w1..w7 existed in history or sidebar
    const nextName = nextFreshWorkerName(
      {
        swarm: "订单接口重构",
        agents: {
          "订单接口重构-w1": { name: "订单接口重构-w1", role: "worker" },
          "订单接口重构-w5": { name: "订单接口重构-w5", role: "worker" },
        },
        tasks: [{ id: 18, assignee: "订单接口重构-w7", status: "done" }],
      },
      { sidebarEntries: [{ title: "订单接口重构-w4" }] },
    );
    assert.equal(nextName, "订单接口重构-w8");

    // Cross-board wait: #4 blocked explicitly on peer board 02 -> do NOT burn a Manager wakeup while 02 is unfinished
    const peerBlocked = {
      swarm: "03_发布收官",
      project: "/Users/demo/Projects/real-app",
      createdAt: new Date(nowMs).toISOString(),
      agents: { "03-w1": { name: "03-w1", role: "worker", lastSeen: new Date(nowMs).toISOString() } },
      tasks: [
        { id: 1, title: "A", status: "done", assignee: "03-w1", dependsOn: [] },
        { id: 2, title: "B", status: "done", assignee: "03-w1", dependsOn: [] },
        { id: 4, title: "Gate", status: "blocked", assignee: "03-w1", dependsOn: [1, 2], notes: [{ by: "03-mgr-1", text: "唯一外部阻塞：前置看板02_支付链路重构仅 4/6 done" }] },
      ],
    };
    const peersOpen = [{ swarm: "03_发布收官", finished: false }, { swarm: "02_支付链路重构", finished: false }];
    const peersDone = [{ swarm: "03_发布收官", finished: false }, { swarm: "02_支付链路重构", finished: true }];
    assert.deepEqual(blockedWaitingOnPeerBoards(peerBlocked, [peerBlocked.tasks[2]], peersOpen), ["02_支付链路重构"]);
    const cPeerWait = evaluateCloseoutReadiness(peerBlocked, { ops: { idleSince: nowMs - 65_000 }, nowMs, projectBoards: peersOpen });
    assert.equal(cPeerWait.ready, false);
    assert.equal(cPeerWait.reason, "waiting_peer_board");
    const cPeerFreed = evaluateCloseoutReadiness(peerBlocked, { ops: { idleSince: nowMs - 65_000 }, nowMs, projectBoards: peersDone });
    assert.equal(cPeerFreed.ready, true, "once the peer board finishes, the blocked board must be eligible for a Manager again");
    assert.equal(cPeerFreed.triggerKind, "manager_blocked_triage");
    assert.notEqual(
      closeoutContextFingerprint(peerBlocked, peersOpen),
      closeoutContextFingerprint(peerBlocked, peersDone),
      "peer board completion must change the closeout fingerprint (re-arms exhausted wakeup budget)",
    );
  }

  // 5. Full SwarmSupervisor E2E Cycle: Interrupted Task Auto-Reply + 96% Manager Wakeup
  {
    const boardStore = await openBoard("测试重构", tmpProj);
    await boardStore.update((st) => {
      st.goal = "测试 Supervisor 自动调度闭环";
      st.project = tmpProj;
      st.agents["测试重构-w1"] = { name: "测试重构-w1", role: "worker", status: "online", lastSeen: new Date().toISOString() };
      st.tasks.push(
        { id: 1, title: "已完成子任务", status: "done", assignee: "测试重构-w1", dependsOn: [], result: "all tests passed" },
        { id: 2, title: "断流中断子任务", status: "in_progress", assignee: "测试重构-w1", dependsOn: [1], progress: 60, updatedAt: new Date().toISOString() },
      );
    });

    const sentReplies = [];
    const wokenManagers = [];
    const mockBridge = {
      baseUrl: "http://127.0.0.1:56433",
      health: async () => ({ ok: true, authorized: true, launcher_lock_active: false, external_supervisor_active: true }),
      listSidebar: async () => ({
        ok: true,
        user_interacting: false,
        idle_seconds: 30,
        entries: [{ id: "conv-w1", title: "测试重构-w1", is_in_progress: false, is_ready: true, is_flagged: false, is_selected: false }],
      }),
      inspectChat: async () => ({
        ok: true,
        is_streaming: false,
        composer_draft_empty: true,
        last_assistant_reply: "执行工具时发生 REMOTE_TOOL_DEVICE_UNREACHABLE: Client stream disconnected",
        error_banner: "",
        hard_filter: null,
      }),
      sendReply: async (req) => {
        sentReplies.push(req);
        return { ok: true, sent: true, note: "mock sent" };
      },
      clearBlueDot: async () => ({ ok: true, cleared: true }),
    };

    const supervisor = new SwarmSupervisor({
      homeDir: tmpHome,
      axConfigPath: path.join(tmpHome, "nonexistent-ax.json"),
      ignoreTempProjects: false,
      bridgeClient: mockBridge,
      listBoardsFn: () => [{ swarm: "测试重构", project: tmpProj, label: "测试重构" }],
      openStoreFn: async () => boardStore,
      launchManagerFn: async (opts) => {
        wokenManagers.push(opts);
        return { ok: true, code: "OK", results: [{ name: opts.name, status: "launched", submitted: true }] };
      },
    });

    // Cycle 1 (forced): detects stopped in_progress #2 with RPC disconnect -> sends reply!
    const r1 = await supervisor.runCycle({ force: true });
    assert.equal(r1.ok, true);
    assert.equal(r1.acted, true);
    assert.equal(sentReplies.length, 1);
    assert.equal(sentReplies[0].conversationId, "conv-w1");
    assert.match(sentReplies[0].text, /继续/);

    const caseAfter = supervisor.store.readTaskCase(tmpProj, "测试重构", 2);
    assert.equal(caseAfter.resumeCount, 1);

    // Now mark #2 done (board hits 100% done, not yet finished!) -> Cycle 2 wakes Closeout Manager!
    await boardStore.update((st) => {
      st.tasks[1].status = "done";
      st.tasks[1].result = "验证通过 exit 0";
    });
    const r2 = await supervisor.runCycle({ force: true });
    assert.equal(r2.ok, true);
    assert.equal(r2.acted, true);
    assert.equal(wokenManagers.length, 1);
    assert.equal(wokenManagers[0].name, "测试重构-mgr-1");
    assert.match(wokenManagers[0].briefing, /done=2\/2/);
  }

  // 5b. Zombie in_progress E2E: user typing in ANOTHER app (global idle 2s) must not starve background nudges;
  //     final report without `swarmctl done` -> nudge; still zombie with no board movement -> auto fresh-window handover.
  {
    const zStore = await openBoard("催单测试", tmpProj);
    const oldIso = new Date(Date.now() - 10 * 60_000).toISOString();
    await zStore.update((st) => {
      st.goal = "催单闭环";
      st.project = tmpProj;
      st.agents["催单测试-w1"] = { name: "催单测试-w1", role: "worker", status: "online", lastSeen: oldIso };
      st.tasks.push(
        { id: 1, title: "前置", status: "done", assignee: "催单测试-w1", dependsOn: [] },
        { id: 2, title: "僵尸任务", status: "in_progress", assignee: "催单测试-w1", dependsOn: [1], progress: 30, claimedAt: oldIso, progressAt: oldIso, updatedAt: oldIso },
      );
    });
    const sent = [];
    const launched = [];
    let globalIdle = 2;
    const zBridge = {
      baseUrl: "http://127.0.0.1:56433",
      health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
      listSidebar: async () => ({
        ok: true,
        user_interacting: false,
        idle_seconds: globalIdle,
        entries: [{ id: "conv-z", title: "催单测试-w1", is_in_progress: false, is_ready: false, is_flagged: false }],
      }),
      inspectChat: async () => ({
        ok: true,
        is_streaming: false,
        has_composer: true,
        composer_draft_empty: true,
        last_assistant_reply: "【已验证通过的闭环功能】vitest exit=0\n【唯一 P0 下一步】运行 swarmctl status 核实 #2 已落盘 [done]",
        error_banner: "",
        hard_filter: null,
      }),
      sendReply: async (req) => {
        sent.push(req);
        return { ok: true, sent: true };
      },
    };
    const zb = new SwarmSupervisor({
      homeDir: tmpHome,
      axConfigPath: path.join(tmpHome, "nonexistent-ax.json"),
      ignoreTempProjects: false,
      bridgeClient: zBridge,
      listBoardsFn: () => [{ swarm: "催单测试", project: tmpProj, label: "催单测试" }],
      openStoreFn: async () => zStore,
      launchFn: async (opts) => {
        launched.push(opts);
        return { ok: true, code: "OK", results: [{ name: opts.workers[0].name, status: "launched", submitted: true }] };
      },
      launchManagerFn: async () => ({ ok: false, code: "NOOP" }),
    });
    const ageGrace = () => {
      for (const k of zb.stoppedFirstSeen.keys()) zb.stoppedFirstSeen.set(k, Date.now() - 120_000);
    };

    const z1 = await zb.runCycle({ force: false });
    assert.notEqual(z1.skipped, "user_active", "global keyboard activity outside Gemini must not skip background supervision");
    ageGrace();
    const z2 = await zb.runCycle({ force: false });
    assert.equal(z2.acted, true);
    assert.equal(sent.length, 1, "zombie task must get exactly one done-or-continue nudge");
    assert.match(sent[0].text, /swarmctl done --task 2/);
    assert.match(sent[0].text, /--status blocked/);
    assert.equal(zb.store.readCards().length, 0, "nudge path must not create a silent human card");
    assert.equal(launched.length, 0, "no foreground launch while user is active (global idle 2s)");

    // Still zombie, zero board movement since the nudge, user now idle -> auto release + fresh-window verification
    const c = zb.store.readTaskCase(tmpProj, "催单测试", 2);
    zb.store.writeTaskCase(tmpProj, "催单测试", 2, { ...c, lastActionAt: Date.now() - 10 * 60_000 });
    globalIdle = 60;
    await zb.runCycle({ force: false }); // re-seed stopped grace after the nudge cleared it
    ageGrace();
    const z3 = await zb.runCycle({ force: false });
    assert.equal(z3.acted, true);
    assert.equal(sent.length, 1, "must not spam a second identical nudge when nothing moved");
    assert.equal(launched.length, 1, "still-zombie task must be auto-handed to a fresh verification window");
    const zAfter = await zStore.view();
    const t2 = zAfter.tasks.find((t) => t.id === 2);
    assert.equal(t2.status, "todo", "handover must release the zombie task back to todo for the fresh window to claim");
    assert.ok(zb.getState().diagnostics, "Supervisor state must expose skip diagnostics");
  }

  // 6. Dashboard Supervisor HTTP Routes & CSRF Guard
  {
    const launchedMgr = [];
    const { server, csrfToken } = await createDashboardServer({
      enableWatcher: false,
      enableSupervisor: false,
      launchManagerFn: async (opts) => {
        launchedMgr.push(opts);
        return { ok: true, code: "OK", results: [{ name: opts.name, submitted: true }] };
      },
      supervisorOptions: {
        homeDir: tmpHome,
        axConfigPath: path.join(tmpHome, "nonexistent-ax.json"),
        bridgeClient: {
          baseUrl: "http://127.0.0.1:56433",
          health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
          listSidebar: async () => ({ ok: true, entries: [], user_interacting: false, idle_seconds: 60 }),
        },
      },
    });
    await new Promise((r) => server.listen(0, "127.0.0.1", r));
    const port = server.address().port;
    const base = `http://127.0.0.1:${port}`;
    try {
      const h = await (await fetch(`${base}/api/health`)).json();
      assert.equal(h.supervisorApi, true);

      const st = await (await fetch(`${base}/api/supervisor/state`)).json();
      assert.equal(st.ok, true);
      assert.equal("apiKey" in st.config, false, "must NEVER leak Relay apiKey in /api/supervisor/state");

      // Missing CSRF token -> 403
      const badToggle = await fetch(`${base}/api/supervisor/toggle`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ enabled: false }),
      });
      assert.equal(badToggle.status, 403);

      // Valid CSRF toggle
      const okToggle = await fetch(`${base}/api/supervisor/toggle`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-swarm-token": csrfToken },
        body: JSON.stringify({ enabled: false }),
      });
      assert.equal(okToggle.status, 200);
      const okToggleJson = await okToggle.json();
      assert.equal(okToggleJson.state.enabled, false);

      // Valid CSRF wake-manager
      const wakeRes = await fetch(`${base}/api/supervisor/wake-manager`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-swarm-token": csrfToken },
        body: JSON.stringify({ swarm: "测试重构", project: tmpProj }),
      });
      assert.equal(wakeRes.status, 200);
      const wakeJson = await wakeRes.json();
      assert.equal(wakeJson.ok, true);
      assert.equal(launchedMgr.length, 1);

      // Dashboard HTML includes AI Supervisor console
      const html = await (await fetch(`${base}/`)).text();
      assert.match(html, /Supervisor/);
      assert.match(html, /supervisorWakeMgrBtn/);
    } finally {
      server.close();
    }
  }

  // 7. Config loader reads GeminiAXBridge config without throwing or exposing secrets
  {
    const fakeAx = path.join(tmpHome, "fake-ax.json");
    fs.writeFileSync(
      fakeAx,
      JSON.stringify({
        swarm_auto_resume: {
          llm_enabled: true,
          llm_base_url: "https://relay.example.com/v1",
          llm_api_key: "sk-secret-do-not-expose",
          llm_model: "gpt-4o-mini",
          llm_reasoning_effort: "low",
          llm_timeout_sec: 30,
        },
      }),
    );
    const cfg = loadSupervisorConfig({ axConfigPath: fakeAx, supervisorConfigPath: path.join(tmpHome, "no-override.json") });
    assert.equal(cfg.llm.enabled, true);
    assert.equal(cfg.llm.configured, true);
    assert.equal(cfg.llm.model, "gpt-4o-mini");
    assert.equal(cfg.llm.host, "relay.example.com");
  }

  // 8. Regression tests for audited live bugs (B1 sidebar failure fail-closed, B2 defer_wait cooldown, B3 convId mapping, B4 pendingLaunch anti-double-spawn, B5 stale card auto-prune)
  {
    const regProj = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-reg-proj-"));
    const regHome = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-reg-home-"));
    try {
      const regStore = await openBoard("回归验证", regProj);
      const oldIso = new Date(Date.now() - 40 * 60_000).toISOString();
      await regStore.update((st) => {
        st.goal = "回归测试";
        st.project = regProj;
        st.agents["回归验证-w1"] = { name: "回归验证-w1", role: "worker", status: "online", lastSeen: oldIso };
        st.tasks.push(
          { id: 1, title: "进行中任务", status: "in_progress", assignee: "回归验证-w1", updatedAt: oldIso, dependsOn: [] },
          { id: 2, title: "可领任务", status: "todo", assignee: null, updatedAt: new Date().toISOString(), dependsOn: [] },
        );
      });

      // B1: /sidebar failure must abort fail-closed and NEVER create fake missing cards
      const bFail = new SwarmSupervisor({
        homeDir: regHome,
        axConfigPath: path.join(regHome, "none.json"),
        ignoreTempProjects: false,
        listBoardsFn: () => [{ swarm: "回归验证", project: regProj, label: "回归验证" }],
        openStoreFn: async () => regStore,
        bridgeClient: {
          baseUrl: "http://127.0.0.1:56433",
          health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
          listSidebar: async () => ({ ok: false, error: "bridge_timeout" }),
        },
      });
      const rf = await bFail.runCycle({ force: true });
      assert.equal(rf.skipped, "sidebar_unavailable");
      assert.equal(bFail.store.readCards().length, 0, "B1: failed /sidebar must NEVER generate fake missing cards");

      // B2: defer_wait must write lastActionAt so next cycle does NOT loop inspecting/calling AI
      let inspectCalls = 0;
      const bDefer = new SwarmSupervisor({
        homeDir: regHome,
        axConfigPath: path.join(regHome, "none.json"),
        ignoreTempProjects: false,
        launchFn: async () => ({ ok: false, code: "MOCK_UNEXPECTED_LAUNCH", results: [] }),
        launchManagerFn: async () => ({ ok: false, code: "MOCK_UNEXPECTED_MGR", results: [] }),
        listBoardsFn: () => [{ swarm: "回归验证", project: regProj, label: "回归验证" }],
        openStoreFn: async () => regStore,
        bridgeClient: {
          baseUrl: "http://127.0.0.1:56433",
          health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
          listSidebar: async () => ({
            ok: true,
            user_interacting: false,
            idle_seconds: 60,
            entries: [{ id: "c-w1", title: "回归验证-w1", is_in_progress: false, is_ready: true, is_flagged: false, is_selected: false }],
          }),
          inspectChat: async () => {
            inspectCalls++;
            return { ok: true, is_streaming: false, last_assistant_reply: "still thinking", error_banner: "" };
          },
        },
      });
      bDefer.decideInterruptedTask = async () => ({ action: "defer_wait", reason: "暂缓一轮", source: "llm" });
      await bDefer.runCycle({ force: true });
      assert.equal(inspectCalls, 1);
      const caseAfterDefer = bDefer.store.readTaskCase(regProj, "回归验证", 1);
      assert.ok(caseAfterDefer.lastActionAt > 0, "B2: defer_wait must persist lastActionAt cooldown");
      await bDefer.runCycle({ force: false });
      assert.equal(inspectCalls, 1, "B2: must NOT re-inspect during cooldown after defer_wait");

      // B4 + B3 + B5: mark #1 done (auto-prunes any stale card for #1), leave 1 runnable #2 -> Phase B launches w2 ONCE and stores convId & pendingLaunch so next cycle does NOT double-spawn w3!
      bDefer.store.upsertCard({ dedupKey: "missing:stale-1", swarm: "回归验证", project: regProj, taskId: 1, title: "旧失联卡" });
      assert.equal(bDefer.store.readCards().length, 1);
      await regStore.update((st) => {
        st.tasks[0].status = "done";
        st.tasks[0].updatedAt = new Date().toISOString();
      });
      const launchedWorkers = [];
      bDefer.launchFn = async (opts) => {
        launchedWorkers.push(opts.workers[0].name);
        return {
          ok: true,
          code: "OK",
          results: [{ name: opts.workers[0].name, status: "launched", submitted: true, conversationId: "sidebar.conversation.c_w2_exact" }],
        };
      };
      const rb1 = await bDefer.runCycle({ force: true });
      assert.equal(rb1.acted, true);
      assert.deepEqual(launchedWorkers, ["回归验证-w2"]);
      assert.equal(bDefer.store.readCards().length, 0, "B5: card for completed task #1 must be auto-pruned");
      const opsAfterLaunch = bDefer.store.readBoardOps(regProj, "回归验证");
      assert.equal(opsAfterLaunch.conversationIdByAgent["回归验证-w2"], "sidebar.conversation.c_w2_exact", "B3: conversationId persisted");

      // Immediately run again (even forced!) while #2 is still unclaimed -> pendingLaunch prevents double-spawning w3!
      const rb2 = await bDefer.runCycle({ force: true });
      assert.equal(rb2.acted, false, "B4: must NOT double-spawn a 2nd worker for the same 1 runnable task while w2 is starting");
      assert.deepEqual(launchedWorkers, ["回归验证-w2"]);

      // Business Closure 1: handover_new_window MUST release stuck in_progress task back to todo AND unlock old files before launching!
      await regStore.update((st) => {
        st.tasks[1].status = "in_progress";
        st.tasks[1].assignee = "回归验证-w2";
        st.locks["src/foo.ts"] = { by: "回归验证-w2", taskId: 2, at: new Date().toISOString() };
      });
      const hoRes = await bDefer._launchHandoverWorker({
        project: regProj,
        swarm: "回归验证",
        taskId: 2,
        handoffBrief: "接管 #2",
        reason: "原窗失联",
      });
      assert.equal(hoRes.ok, true);
      assert.equal(hoRes.taskReleased, true, "handover must return dead in_progress task to todo");
      assert.equal(hoRes.unlockedCount, 1, "handover must release old worker file lock");
      const postHoState = await regStore.view();
      assert.equal(postHoState.tasks[1].status, "todo");
      assert.equal(postHoState.tasks[1].assignee, hoRes.workerName, "handover reserves task for replacement worker to prevent TOCTOU claim steal");
      assert.equal(postHoState.locks["src/foo.ts"], undefined);

      // Business Closure 2: mark_done_and_clear nudges worker 1st time, escalates card 2nd time!
      await regStore.update((st) => {
        st.tasks[1].status = "in_progress";
        st.tasks[1].assignee = "回归验证-w3";
        st.tasks[1].updatedAt = oldIso;
      });
      const nudgedTexts = [];
      const bNudge = new SwarmSupervisor({
        homeDir: regHome,
        axConfigPath: path.join(regHome, "none.json"),
        ignoreTempProjects: false,
        launchFn: async () => ({ ok: false, code: "MOCK_UNEXPECTED_LAUNCH", results: [] }),
        launchManagerFn: async () => ({ ok: false, code: "MOCK_UNEXPECTED_MGR", results: [] }),
        listBoardsFn: () => [{ swarm: "回归验证", project: regProj, label: "回归验证" }],
        openStoreFn: async () => regStore,
        bridgeClient: {
          baseUrl: "http://127.0.0.1:56433",
          health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
          listSidebar: async () => ({
            ok: true,
            user_interacting: false,
            idle_seconds: 60,
            entries: [{ id: "c-w3", title: "回归验证-w3", is_in_progress: false, is_ready: true, is_flagged: false, is_selected: false }],
          }),
          inspectChat: async () => ({ ok: true, is_streaming: false, last_assistant_reply: "已完成任务，进入空闲", error_banner: "" }),
          sendReply: async (r) => {
            nudgedTexts.push(r.text);
            return { ok: true, sent: true };
          },
        },
      });
      bNudge.decideInterruptedTask = async () => ({ action: "mark_done_and_clear", reason: "自称完成", source: "llm" });
      await bNudge.runCycle({ force: true });
      assert.equal(nudgedTexts.length, 1);
      assert.match(nudgedTexts[0], /swarmctl done --task 2/);
      await bNudge.runCycle({ force: true });
      assert.ok(bNudge.store.readCards().some((c) => c.title.includes("仍未提交 swarmctl done")), "2nd zombie occurrence escalates card");

      // Business Closure 3: Cross-board same-project lock conflict detection
      const lockAudit = collectProjectLocks(
        [
          { state: { project: regProj, swarm: "board-a", locks: { "src/shared.ts": { by: "a-w1", taskId: 1 } } } },
          { state: { project: regProj, swarm: "board-b", locks: { "src/shared.ts": { by: "b-w2", taskId: 3 }, "src/b.ts": { by: "b-w2", taskId: 3 } } } },
        ],
        regProj,
        "board-a",
        "a-w1",
      );
      assert.equal(lockAudit.crossBoard.length, 2);
      assert.equal(lockAudit.conflicts.length, 1);
      assert.equal(lockAudit.conflicts[0].file, "src/shared.ts");

      // Business Closure 4: Per-board managed toggle skips unmanaged board completely
      bNudge.setBoardManaged(regProj, "回归验证", false);
      assert.equal(bNudge.isBoardManaged(regProj, "回归验证"), false);
      const skippedRes = await bNudge.runCycle({ force: true });
      assert.equal(skippedRes.acted, false, "unmanaged board must NOT be acted upon automatically");
      assert.equal(bNudge.getState().boards[0].closeoutStatus, "unmanaged");

      // Business Closure 5: 15-minute manager cooldown & manager_recently_active guard
      const recentMgrIso = new Date().toISOString();
      const mgrActiveBoard = {
        swarm: "closeout-board",
        project: "/Users/demo/Projects/DemoApp",
        createdAt: recentMgrIso,
        agents: {
          "closeout-board-w1": { name: "closeout-board-w1", role: "worker", lastSeen: recentMgrIso },
          "closeout-board-mgr-1": { name: "closeout-board-mgr-1", role: "manager", lastSeen: recentMgrIso },
        },
        tasks: [{ id: 1, title: "Done", status: "done", assignee: "closeout-board-w1", updatedAt: recentMgrIso, dependsOn: [] }],
      };
      assert.equal(
        evaluateCloseoutReadiness(mgrActiveBoard, { ops: { idleSince: Date.now() - 120_000, managerWakeups: 1 }, nowMs: Date.now() }).reason,
        "manager_recently_active",
      );

      // Business Closure 6: Fuzzy discovery of Gemini-renamed blue-dot chats ("DemoApp API网关重构执行")
      const cands = findRenamedBlueDotCandidates(
        [
          { id: "c1", title: "DemoApp API网关重构执行", is_ready: true, is_in_progress: false, is_flagged: false },
          { id: "c2", title: "api网关重构-w4", is_ready: true, is_in_progress: false, is_flagged: false },
          { id: "c3", title: "无关聊天", is_ready: true, is_in_progress: false, is_flagged: false },
        ],
        "api网关重构",
        {},
      );
      assert.deepEqual(cands.map((c) => c.id), ["c1"], "must match renamed board blue-dot chat while skipping explicit -w4 suffix");

      // Business Closure 7: Dropdown live running vs stopped classification using Gemini sidebar + swapped Chinese titles
      assert.equal(sidebarTitleMatchesBoard("DemoApp 错误与表单重构", "表单与错误重构"), true);
      assert.equal(sidebarTitleMatchesBoard("DemoApp 项目错误与表单重构", "表单与错误重构"), true);
      assert.equal(sidebarTitleMatchesBoard("DemoApp 权限管理重构任务", "表单与错误重构"), false);
      assert.equal(sidebarTitleMatchesBoard("DemoApp API网关重构开发", "api网关重构"), true);

      const nowTest = Date.now();
      const staleIso = new Date(nowTest - 35 * 60_000).toISOString(); // > 15m old board timestamp (used to falsely show 停!)
      const liveBoardState = {
        swarm: "表单与错误重构",
        project: "/Users/demo/Projects/DemoApp",
        agents: {
          "表单与错误重构-w10": { name: "表单与错误重构-w10", lastSeen: staleIso },
          "表单与错误重构-w11": { name: "表单与错误重构-w11", lastSeen: staleIso },
        },
        tasks: [
          { id: 8, status: "in_progress", assignee: "表单与错误重构-w10", claimedAt: staleIso, updatedAt: staleIso },
          { id: 9, status: "in_progress", assignee: "表单与错误重构-w11", claimedAt: staleIso, updatedAt: staleIso },
        ],
      };
      const clsLive = classifyBoardInProgressTasks(liveBoardState, {
        sidebarFresh: true,
        sidebarEntries: [
          { id: "c_10", title: "DemoApp 错误与表单重构", is_in_progress: true },
          { id: "c_11", title: "DemoApp 项目错误与表单重构", is_in_progress: true },
        ],
        ops: { conversationIdByAgent: { "表单与错误重构-w10": "c_10", "表单与错误重构-w11": "c_11" } },
        nowMs: nowTest,
      });
      assert.equal(clsLive.activeRunning, 2, "actively streaming sidebar tasks must show 跑 even if >15m since last swarmctl call");
      assert.equal(clsLive.stalledInProgress, 0);

      // When one sidebar chat actually stops streaming (>2m since last update), it accurately reports 1跑/1停
      const clsMixed = classifyBoardInProgressTasks(liveBoardState, {
        sidebarFresh: true,
        sidebarEntries: [
          { id: "c_10", title: "DemoApp 错误与表单重构", is_in_progress: true },
          { id: "c_11", title: "DemoApp 项目错误与表单重构", is_in_progress: false, is_ready: true },
        ],
        ops: { conversationIdByAgent: { "表单与错误重构-w10": "c_10", "表单与错误重构-w11": "c_11" } },
        nowMs: nowTest,
      });
      assert.equal(clsMixed.activeRunning, 1);
      assert.equal(clsMixed.stalledInProgress, 1);

      // Regression: scan_queue_timeout on a bloated stale session must NOT silently spin forever — auto-handover to clean window
      {
        const toBoard = await openBoard("体检超时救援", regProj);
        const staleOldIso = new Date(Date.now() - 45 * 60_000).toISOString();
        await toBoard.update((st) => {
          st.goal = "测试 inspectChat scan_queue_timeout 自动换新窗救援";
          st.project = regProj;
          st.agents["体检超时救援-w3"] = { name: "体检超时救援-w3", role: "worker", status: "online", lastSeen: staleOldIso };
          st.tasks.push({
            id: 3,
            title: "长对话体检超时子任务",
            status: "in_progress",
            assignee: "体检超时救援-w3",
            dependsOn: [],
            progress: 65,
            claimedAt: staleOldIso,
            updatedAt: staleOldIso,
            progressAt: staleOldIso,
          });
          st.locks["src/bloated.tsx"] = { by: "体检超时救援-w3", taskId: 3, at: staleOldIso };
        });

        const toStore = new SupervisorCaseStore(regHome);
        const toOps = toStore.readBoardOps(regProj, "体检超时救援");
        toOps.conversationIdByAgent["体检超时救援-w3"] = "sidebar.conversation.c_bloated_w3";
        toStore.writeBoardOps(regProj, "体检超时救援", toOps);

        let handedOverName = null;
        const toSup = new SwarmSupervisor({
          homeDir: regHome,
          axConfigPath: path.join(regHome, "no-ax.json"),
          supervisorConfigPath: path.join(regHome, "to-supervisor-config.json"),
          ignoreTempProjects: false,
          notifyFn: () => {},
          listBoardsFn: () => [{ swarm: "体检超时救援", project: regProj, label: "体检超时救援" }],
          openStoreFn: async () => toBoard,
          launchFn: async ({ workers }) => {
            handedOverName = workers?.[0]?.name || null;
            return { ok: true, results: workers.map((w) => ({ name: w.name, ok: true })) };
          },
          bridgeClient: {
            baseUrl: "http://127.0.0.1:56433",
            health: async () => ({ ok: true, authorized: true, launcher_lock_active: false, external_supervisor_active: true }),
            listSidebar: async () => ({
              ok: true,
              user_interacting: false,
              idle_seconds: 60,
              entries: [
                { id: "sidebar.conversation.c_bloated_w3", title: "DemoApp超长会话", is_in_progress: false, is_ready: false, is_flagged: false, is_selected: false },
              ],
            }),
            inspectChat: async () => ({ ok: false, status: 503, error: "scan_queue_timeout" }),
            sendReply: async () => ({ ok: true, sent: true }),
            clearBlueDot: async () => ({ ok: true }),
          },
        });
        toSup.config.enabled = true;
        toSup.config.staleSilenceMinutes = 25;

        const rTo = await toSup.runCycle({ force: true });
        assert.equal(rTo.acted, true, "scan_queue_timeout on stale session must trigger auto-handover instead of silently looping");
        assert.ok(handedOverName, "must spawn clean handover worker");
        const afterTo = await toBoard.view();
        assert.equal(afterTo.tasks[0].status, "todo", "old stuck task must be released to todo");
        assert.equal(Object.keys(afterTo.locks || {}).length, 0, "old stuck locks must be released");
        const toCase = toStore.readTaskCase(regProj, "体检超时救援", 3);
        assert.equal(toCase.handoverCount, 1);
      }

      // Regression: Wave-2 todo task pre-assigned to a retired/offline Wave-1 worker must be unassigned BEFORE spawning fresh worker
      {
        const paBoard = await openBoard("预指派防空转", regProj);
        const recentIso = new Date(Date.now() - 15 * 60_000).toISOString();
        await paBoard.update((st) => {
          st.goal = "测试预指派离线 worker 的 todo 解绑";
          st.project = regProj;
          st.agents["预指派防空转-w2"] = { name: "预指派防空转-w2", role: "worker", status: "offline", lastSeen: recentIso };
          st.tasks.push(
            { id: 1, title: "Wave1已完成", status: "done", assignee: "预指派防空转-w2", dependsOn: [], updatedAt: recentIso },
            { id: 2, title: "Wave2预指派终验", status: "todo", assignee: "预指派防空转-w2", dependsOn: [1], updatedAt: recentIso },
          );
        });

        let spawnedWaveWorker = null;
        const paSup = new SwarmSupervisor({
          homeDir: regHome,
          axConfigPath: path.join(regHome, "no-ax.json"),
          supervisorConfigPath: path.join(regHome, "pa-supervisor-config.json"),
          ignoreTempProjects: false,
          notifyFn: () => {},
          listBoardsFn: () => [{ swarm: "预指派防空转", project: regProj, label: "预指派防空转" }],
          openStoreFn: async () => paBoard,
          launchFn: async ({ workers }) => {
            spawnedWaveWorker = workers?.[0]?.name || null;
            return { ok: true, results: workers.map((w) => ({ name: w.name, ok: true })) };
          },
          bridgeClient: {
            baseUrl: "http://127.0.0.1:56433",
            health: async () => ({ ok: true, authorized: true, launcher_lock_active: false, external_supervisor_active: true }),
            listSidebar: async () => ({
              ok: true,
              user_interacting: false,
              idle_seconds: 60,
              entries: [],
            }),
            inspectChat: async () => ({ ok: true, is_streaming: false }),
            sendReply: async () => ({ ok: true, sent: true }),
            clearBlueDot: async () => ({ ok: true }),
          },
        });
        paSup.config.enabled = true;

        const rPa = await paSup.runCycle({ force: true });
        assert.equal(rPa.acted, true, "must unassign stale pre-assigned todo and launch 1 fresh worker");
        assert.ok(spawnedWaveWorker, "must launch a fresh wave worker");
        const afterPa = await paBoard.view();
        assert.notEqual(afterPa.tasks[1].assignee, "预指派防空转-w2", "stale offline pre-assignment must be cleared");
        assert.equal(
          afterPa.tasks[1].assignee,
          spawnedWaveWorker,
          "wave_relay must immediately reserve #2 for the freshly launched worker so Line 1 carries its task badge",
        );
      }

      // Regression: Missing-worker anti-false-alarm (partial snapshot + 3-cycle debounce + allowScroll verify) & live-title rebind
      {
        const m1 = matchSidebarForAssignee(
          [
            { id: "c_old", title: "DemoApp 旧空闲会话", is_in_progress: false, is_ready: false },
            { id: "c_w30", title: "已以署名 demo-w30 认领 Task #30", is_in_progress: true },
            { id: "c_real", title: "已以署名 demo-w3 认领 Task #3", is_in_progress: true },
          ],
          "demo-w3",
          { "demo-w3": "c_old" },
        );
        assert.equal(m1.entry?.id, "c_real", "must self-heal stale mapped ID to actively streaming session carrying exact agent signature");
        assert.equal(m1.matchedBy, "live_title_rebind");

        const mBound = matchSidebarForAssignee(
          [{ id: "c_w30", title: "已以署名 demo-w30 认领 Task #30", is_in_progress: true }],
          "demo-w3",
          {},
        );
        assert.equal(mBound.entry, null, "agent boundary match must NEVER confuse demo-w3 with demo-w30");

        const ghostBoard = await openBoard("防假失联验证", regProj);
        const oldGhostIso = new Date(Date.now() - 40 * 60_000).toISOString();
        await ghostBoard.update((st) => {
          st.goal = "防假失联与自愈重绑回归";
          st.project = regProj;
          st.agents["防假失联验证-w3"] = { name: "防假失联验证-w3", role: "worker", status: "online", lastSeen: oldGhostIso };
          st.tasks.push({
            id: 3,
            title: "长耗时在跑任务",
            status: "in_progress",
            assignee: "防假失联验证-w3",
            dependsOn: [],
            claimedAt: oldGhostIso,
            updatedAt: oldGhostIso,
          });
        });
        const gStore = new SupervisorCaseStore(regHome);
        const gOps = gStore.readBoardOps(regProj, "防假失联验证");
        gOps.conversationIdByAgent["防假失联验证-w3"] = "c_stale_idle";
        gStore.writeBoardOps(regProj, "防假失联验证", gOps);
        gStore.upsertCard({
          dedupKey: "inspect_failed:x#3",
          swarm: "防假失联验证",
          project: regProj,
          taskId: 3,
          assignee: "防假失联验证-w3",
          title: "旧体检超时卡",
        });

        let ghostNotifies = 0;
        let deepCalls = 0;
        let inspectCount = 0;
        let sidebarMode = "partial";
        const ghostSup = new SwarmSupervisor({
          homeDir: regHome,
          axConfigPath: path.join(regHome, "no-ax.json"),
          supervisorConfigPath: path.join(regHome, "ghost-supervisor.json"),
          ignoreTempProjects: false,
          notifyFn: () => {
            ghostNotifies++;
          },
          listBoardsFn: () => [{ swarm: "防假失联验证", project: regProj, label: "防假失联验证" }],
          openStoreFn: async () => ghostBoard,
          launchFn: async () => ({ ok: false, code: "UNEXPECTED_LAUNCH", results: [] }),
          bridgeClient: {
            baseUrl: "http://127.0.0.1:56433",
            health: async () => ({ ok: true, authorized: true, launcher_lock_active: false, external_supervisor_active: true }),
            listSidebar: async ({ allowScroll = false } = {}) => {
              if (allowScroll) {
                deepCalls++;
                if (sidebarMode === "deep_found") {
                  return {
                    ok: true,
                    user_interacting: false,
                    idle_seconds: 60,
                    entries: [{ id: "c_live_real", title: "已以署名 防假失联验证-w3 认领 #3", is_in_progress: true }],
                  };
                }
                return { ok: true, user_interacting: false, idle_seconds: 60, entries: [] };
              }
              if (sidebarMode === "partial") {
                return { ok: true, sidebar_partial: true, user_interacting: false, idle_seconds: 60, entries: [{ id: "c_other", title: "其他对话" }] };
              }
              if (sidebarMode === "rebind_live") {
                return {
                  ok: true,
                  sidebar_partial: false,
                  user_interacting: false,
                  idle_seconds: 60,
                  entries: [
                    { id: "c_stale_idle", title: "旧空闲窗", is_in_progress: false, is_ready: false },
                    { id: "c_live_real", title: "已以署名 防假失联验证-w3 认领 #3", is_in_progress: true },
                  ],
                };
              }
              return { ok: true, sidebar_partial: false, user_interacting: false, idle_seconds: 60, entries: [{ id: "c_other", title: "其他对话" }] };
            },
            inspectChat: async () => {
              inspectCount++;
              return { ok: true, is_streaming: false };
            },
          },
        });
        ghostSup.config.enabled = true;
        ghostSup.config.staleSilenceMinutes = 25;

        // 1) Partial sidebar snapshot -> 0 alarms, 0 deep calls
        await ghostSup.runCycle({ force: false });
        assert.equal(ghostNotifies, 0);
        assert.equal(deepCalls, 0);

        // 2) Two transient misses (< 3 consecutive strikes) -> STILL 0 alarms, 0 deep calls
        sidebarMode = "deep_found";
        await ghostSup.runCycle({ force: false });
        await ghostSup.runCycle({ force: false });
        assert.equal(ghostNotifies, 0);
        assert.equal(deepCalls, 0);

        // 3) 3rd consecutive miss triggers allowScroll verification -> finds live worker -> auto-rebinds, 0 alarms!
        await ghostSup.runCycle({ force: false });
        assert.equal(deepCalls, 1);
        assert.equal(ghostNotifies, 0);
        assert.equal(gStore.readBoardOps(regProj, "防假失联验证").conversationIdByAgent["防假失联验证-w3"], "c_live_real");

        // 4) Reset ops to stale idle ID, run normal cycle with live rebind -> clears stale inspect_failed card & skips inspectChat!
        gOps.conversationIdByAgent["防假失联验证-w3"] = "c_stale_idle";
        gStore.writeBoardOps(regProj, "防假失联验证", gOps);
        sidebarMode = "rebind_live";
        await ghostSup.runCycle({ force: false });
        assert.equal(inspectCount, 0, "must NOT inspect dead old window when live session carries exact agent signature");
        assert.equal(gStore.readBoardOps(regProj, "防假失联验证").conversationIdByAgent["防假失联验证-w3"], "c_live_real");
        assert.equal(gStore.readCards().some((c) => c.swarm === "防假失联验证"), false, "stale inspect_failed card must auto-prune once live worker matched");

        // 5) LLM defer_wait guardrail + legacy is_ready= sanitization when composer_ready=true & explicit continue prompt
        let capturedLlmBody = null;
        const guardSup = new SwarmSupervisor({
          homeDir: regHome,
          axConfigPath: path.join(regHome, "no-ax.json"),
          supervisorConfigPath: path.join(regHome, "guard-supervisor.json"),
          ignoreTempProjects: false,
          fetchFn: async (_url, init) => {
            capturedLlmBody = JSON.parse(init.body);
            return {
              ok: true,
              json: async () => ({ choices: [{ message: { content: JSON.stringify({ action: "defer_wait", reason: "再观察一轮" }) } }] }),
            };
          },
        });
        guardSup.config.llm = { enabled: true, configured: true, baseUrl: "https://relay.example.com/v1", apiKey: "k", model: "gpt-4o-mini", timeoutSec: 10 };
        const dec = await guardSup.decideInterruptedTask({
          state: { swarm: "防假失联验证", project: regProj, goal: "test", locks: {} },
          task: { id: 2, title: "Wave2", assignee: "防假失联验证-w2", progress: 50 },
          chatSnap: { is_streaming: false, has_composer: true, composer_draft_empty: true, error_banner: "", last_assistant_reply: "会话已触及120步上限，请回复 「继续」接续完成。" },
          caseFile: { resumeCount: 0, chronicle: [{ at: new Date().toISOString(), kind: "inspected", note: "is_ready=false, banner=none" }] },
        });
        const sentUserPayload = JSON.parse(capturedLlmBody.messages[1].content);
        assert.equal(sentUserPayload.chat_snapshot.composer_ready, true);
        assert.equal(sentUserPayload.case_history.chronicle[0].note, "unread_dot=false, banner=none");
        assert.equal(dec.action, "reply_current", "overly cautious LLM defer_wait must be overridden for explicit step-cap continue with ready composer");
      }

      // 6) Cloud subagent callback local-channel drop: deterministic zero-LLM recovery without burning resumeCount
      {
        const cbReply = [
          "内置只读审查子代理（Code Reviewer）已完成独立代码审计，裁决结果为 VERDICT: PASS（0 Critical, 0 Major, 0 Minor）。",
          "由于当前回合由云端子代理回调唤醒（Automated subagent execution update），桌面端本机工具通道 client:run_command 未随回调挂载，暂无法直接在本回合调用本机 /opt/homebrew/bin/swarmctl done。",
          "请回复继续以恢复本机命令通道，我将立即清理临时测试目录并执行最终的 swarmctl done --task 7 提交结单回执。",
        ].join("\n");

        assert.equal(isSubagentCallbackChannelDrop(cbReply), true);
        assert.equal(
          isSubagentCallbackChannelDrop("由于当前子代理唤醒回调回合未挂载本地命令执行通道，任务保持 in_progress 等待续跑。请回复「继续」以恢复本地命令通道。"),
          true,
        );
        assert.equal(
          isSubagentCallbackChannelDrop("当前处于子代理自动回调唤醒回合，本机命令通道暂未挂载（任务仍保持 in_progress 及文件锁）。请回复「继续」。"),
          true,
        );
        assert.equal(
          isSubagentCallbackChannelDrop("Automated subagent execution update received, but local tool client:run_command is not attached."),
          true,
        );
        assert.equal(isSubagentCallbackChannelDrop("会话已触及120步上限，请回复 「继续」接续完成。"), false);
        assert.equal(
          isSubagentCallbackChannelDrop(`${cbReply}\n另：发现实质冲突，请人工决策采用方案 A 还是方案 B。`),
          false,
          "fail-closed: human decision / conflict must never be hijacked by callback recovery",
        );

        const conflictDec = deterministicTaskFallback({
          task: { id: 7, title: "Wave3", assignee: "回调验证-w1" },
          chatSnap: { last_assistant_reply: `${cbReply}\n发现实质冲突，请人工决策。`, error_banner: "" },
          caseFile: { resumeCount: 0, callbackRecoveryCount: 0 },
        });
        assert.equal(conflictDec.action, "escalate_human");

        const capDec = deterministicTaskFallback({
          task: { id: 7, title: "Wave3", assignee: "回调验证-w1" },
          chatSnap: { last_assistant_reply: cbReply, error_banner: "" },
          caseFile: { resumeCount: 0, callbackRecoveryCount: 6 },
        });
        assert.equal(capDec.action, "handover_new_window");
        assert.equal(capDec.source, "rules_subagent_callback");

        const cbHome = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-supervisor-cb-home-"));
        const cbProj = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-supervisor-cb-proj-"));
        try {
          const cbBoard = await openBoard("回调恢复验证", cbProj);
          const cbTs = new Date(Date.now() - 5 * 60_000).toISOString();
          await cbBoard.update((s) => {
            s.goal = "verify subagent callback recovery";
            s.project = cbProj;
            s.agents["回调恢复验证-w1"] = { name: "回调恢复验证-w1", role: "worker", status: "online", lastSeen: cbTs };
            s.tasks.push({
              id: 7,
              title: "Wave3 审计结单",
              status: "in_progress",
              assignee: "回调恢复验证-w1",
              dependsOn: [],
              progress: 90,
              claimedAt: cbTs,
              updatedAt: cbTs,
            });
          });
          const cbStore = new SupervisorCaseStore(cbHome);
          const cbOps = cbStore.readBoardOps(cbProj, "回调恢复验证");
          cbOps.conversationIdByAgent["回调恢复验证-w1"] = "c_cb_w1";
          cbStore.writeBoardOps(cbProj, "回调恢复验证", cbOps);
          // Exhaust normal resumeCount up to maxResumesPerTask to prove callback recovery does not burn/block on it
          cbStore.writeTaskCase(cbProj, "回调恢复验证", 7, {
            taskId: 7,
            swarm: "回调恢复验证",
            project: cbProj,
            title: "Wave3 审计结单",
            assignee: "回调恢复验证-w1",
            status: "in_progress",
            resumeCount: 3,
            callbackRecoveryCount: 0,
            lastActionAt: 0,
          });

          let cbLlmCalls = 0;
          let cbLaunchCalls = 0;
          const cbSent = [];
          const cbSup = new SwarmSupervisor({
            homeDir: cbHome,
            axConfigPath: path.join(cbHome, "no-ax.json"),
            supervisorConfigPath: path.join(cbHome, "cb-supervisor.json"),
            ignoreTempProjects: false,
            fetchFn: async () => {
              cbLlmCalls++;
              throw new Error("LLM must be bypassed for deterministic callback channel recovery");
            },
            listBoardsFn: () => [{ swarm: "回调恢复验证", project: cbProj, label: "回调恢复验证" }],
            openStoreFn: async () => cbBoard,
            launchFn: async () => {
              cbLaunchCalls++;
              return { ok: false, code: "UNEXPECTED_LAUNCH", results: [] };
            },
            bridgeClient: {
              baseUrl: "http://127.0.0.1:56433",
              health: async () => ({ ok: true, authorized: true, launcher_lock_active: false, external_supervisor_active: true }),
              listSidebar: async () => ({
                ok: true,
                sidebar_partial: false,
                user_interacting: false,
                idle_seconds: 60,
                entries: [{ id: "c_cb_w1", title: "回调恢复验证-w1 #7", is_in_progress: false, is_ready: true }],
              }),
              inspectChat: async () => ({
                ok: true,
                is_streaming: false,
                has_composer: true,
                composer_draft_empty: true,
                error_banner: "",
                last_assistant_reply: cbReply,
              }),
              sendReply: async (payload) => {
                cbSent.push(payload);
                return { ok: true };
              },
            },
          });
          cbSup.config.enabled = true;
          cbSup.config.maxResumesPerTask = 3;
          cbSup.config.llm = { enabled: true, configured: true, baseUrl: "https://relay.example.com/v1", apiKey: "k", model: "gpt-4o-mini", timeoutSec: 10 };

          await cbSup.runCycle({ force: true });
          assert.equal(cbLlmCalls, 0, "subagent callback recovery must skip external LLM completely");
          assert.equal(cbLaunchCalls, 0, "must not handover when callbackRecoveryCount < 6 even if resumeCount == maxResumesPerTask");
          assert.equal(cbSent.length, 1, "must send deterministic continue reply immediately");
          assert.match(cbSent[0].text, /swarmctl done --task 7/);
          assert.match(cbSent[0].text, /不要重复发起审查/);

          const savedCase = cbStore.readTaskCase(cbProj, "回调恢复验证", 7);
          assert.equal(savedCase.resumeCount, 3, "callback recovery must NOT burn abnormal resumeCount");
          assert.equal(savedCase.callbackRecoveryCount, 1, "callbackRecoveryCount must increment independently");
          assert.equal(cbStore.readTimeline()[0]?.kind, "callback_recover");
          assert.equal(cbStore.readCards().length, 0);
        } finally {
          fs.rmSync(cbProj, { recursive: true, force: true });
          fs.rmSync(cbHome, { recursive: true, force: true });
        }
      }

      // 7) False-blocked 120-step / POLICY_DECISION_DENY checkpoint handoff: auto-requeue ONCE -> todo & launch fresh window
      {
        assert.equal(
          isStepCapHandoffBlocked({
            status: "blocked",
            notes: [{ text: "【环境步数硬上限安全停靠】宿主单会话触发 120 次模型调用硬上限（call 119/120），停靠在已验证全绿检查点，待新会话续接剩余项。" }],
          }),
          true,
        );
        assert.equal(
          isStepCapHandoffBlocked({
            status: "blocked",
            notes: [{ text: "触发宿主 POLICY_DECISION_DENY 策略拦截，按协议诚实停靠绿色检查点等待新窗口接力。" }],
          }),
          true,
        );
        // Fail-closed on genuine blockers
        assert.equal(
          isStepCapHandoffBlocked({
            status: "blocked",
            notes: [{ text: "环境与 Connected Folders 沙盒边界阻塞，请补充授权外部资产目录后继续。" }],
          }),
          false,
        );
        assert.equal(
          isStepCapHandoffBlocked({
            status: "blocked",
            notes: [{ text: "触及 120 步上限且发现实质冲突，请人工决策采用方案 A 还是方案 B。" }],
          }),
          false,
        );

        assert.equal(effectiveBoardRespawnCap({ tasks: Array.from({ length: 6 }, () => ({ status: "todo" })) }, 16), 16);
        assert.equal(effectiveBoardRespawnCap({ tasks: Array.from({ length: 26 }, () => ({ status: "todo" })) }, 16), 39);
        assert.equal(effectiveBoardRespawnCap({ tasks: Array.from({ length: 80 }, () => ({ status: "todo" })) }, 16), 80);

        const rqHome = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-supervisor-rq-home-"));
        const rqProj = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-supervisor-rq-proj-"));
        try {
          const rqBoard = await openBoard("步数误标自愈验证", rqProj);
          const nowIso = new Date().toISOString();
          await rqBoard.update((s) => {
            s.goal = "verify step-cap blocked auto-requeue";
            s.project = rqProj;
            s.agents["步数误标自愈验证-w1"] = { name: "步数误标自愈验证-w1", role: "worker", status: "offline", lastSeen: nowIso };
            s.tasks.push(
              { id: 1, title: "前置任务", status: "done", assignee: "步数误标自愈验证-w1", dependsOn: [], updatedAt: nowIso },
              {
                id: 12,
                title: "步数触顶误标任务",
                status: "blocked",
                assignee: "步数误标自愈验证-w1",
                dependsOn: [1],
                updatedAt: nowIso,
                notes: [{ by: "步数误标自愈验证-w1", at: nowIso, text: "宿主单会话触发 120 次模型调用硬上限（call 119/120），停靠检查点待新会话续接。" }],
              },
              {
                id: 18,
                title: "已被 Manager 加锁的阻塞任务",
                status: "blocked",
                assignee: "步数误标自愈验证-w2",
                dependsOn: [1],
                updatedAt: nowIso,
                notes: [{ by: "步数误标自愈验证-w2", at: nowIso, text: "触及 120 步上限停靠检查点待新窗接力。" }],
              },
            );
            s.locks["src/locked.ts"] = { by: "步数误标自愈验证-mgr-1", taskId: 18, at: nowIso };
          });

          const rqLaunched = [];
          const rqSup = new SwarmSupervisor({
            homeDir: rqHome,
            axConfigPath: path.join(rqHome, "no-ax.json"),
            supervisorConfigPath: path.join(rqHome, "rq-supervisor.json"),
            ignoreTempProjects: false,
            listBoardsFn: () => [{ swarm: "步数误标自愈验证", project: rqProj, label: "步数误标自愈验证" }],
            openStoreFn: async () => rqBoard,
            launchFn: async (opts) => {
              rqLaunched.push(opts);
              return { ok: true, code: "OK", results: [{ name: opts.workers[0].name, ok: true, conversationId: "c_fresh_w2" }] };
            },
            bridgeClient: {
              baseUrl: "http://127.0.0.1:56433",
              health: async () => ({ ok: true, authorized: true, launcher_lock_active: false, external_supervisor_active: true }),
              listSidebar: async () => ({ ok: true, sidebar_partial: false, user_interacting: false, idle_seconds: 60, entries: [] }),
            },
          });
          rqSup.config.enabled = true;

          await rqSup.runCycle({ force: true });
          const st1 = await rqBoard.view();
          const t12 = st1.tasks.find((x) => x.id === 12);
          const t18 = st1.tasks.find((x) => x.id === 18);
          assert.equal(t12.status, "todo", "unlocked step-cap blocked task must be auto-requeued to todo");
          assert.equal(t18.status, "blocked", "task locked by manager must NOT be requeued");
          assert.equal(rqLaunched.length, 1, "wave_relay must immediately launch a fresh worker in the same cycle");
          assert.equal(
            t12.assignee,
            rqLaunched[0].workers[0].name,
            "requeued task must be reserved for the newly launched fresh worker (not left on old blocked owner)",
          );
          assert.equal(rqLaunched[0].workers[0].taskId, 12, "fresh worker must receive taskId=12 for Line-1 task badge");

          const rqStore = new SupervisorCaseStore(rqHome);
          assert.equal(rqStore.readTaskCase(rqProj, "步数误标自愈验证", 12).blockedRequeueCount, 1);

          // Simulate second step-cap block on #12 -> must NOT requeue a second time (hard cap = 1)
          await rqBoard.update((s) => {
            const target = s.tasks.find((x) => x.id === 12);
            target.status = "blocked";
            target.assignee = "步数误标自愈验证-w2";
          });
          await rqSup.runCycle({ force: true });
          assert.equal((await rqBoard.view()).tasks.find((x) => x.id === 12).status, "blocked", "must enforce max 1 auto-requeue per task");
          assert.equal(rqLaunched.length, 1);

          // 8) Failed closeout Manager launch must record cooldown immediately & circuit-break after 2 failures (no focus-stealing loop!)
          await rqBoard.update((s) => {
            for (const t of s.tasks) t.status = "done";
            s.locks = {};
          });
          let mgrLaunchAttempts = 0;
          const mgrSup = new SwarmSupervisor({
            homeDir: rqHome,
            axConfigPath: path.join(rqHome, "no-ax.json"),
            supervisorConfigPath: path.join(rqHome, "mgr-supervisor.json"),
            ignoreTempProjects: false,
            listBoardsFn: () => [{ swarm: "步数误标自愈验证", project: rqProj, label: "步数误标自愈验证" }],
            openStoreFn: async () => rqBoard,
            launchManagerFn: async () => {
              mgrLaunchAttempts++;
              return { ok: false, code: "FRONTMOST_LOST", message: "Aborted mid-batch" };
            },
            bridgeClient: {
              baseUrl: "http://127.0.0.1:56433",
              health: async () => ({ ok: true, authorized: true, launcher_lock_active: false, external_supervisor_active: true }),
              listSidebar: async () => ({ ok: true, sidebar_partial: false, user_interacting: false, idle_seconds: 60, entries: [] }),
            },
          });
          mgrSup.config.enabled = true;
          mgrSup.config.managerIdleWaitSec = 0;
          mgrSup.config.managerWakeupCooldownSec = 900;
          const mOps0 = rqStore.readBoardOps(rqProj, "步数误标自愈验证");
          mOps0.idleSince = Date.now() - 120_000;
          mOps0.pendingLaunches = [];
          mOps0.wakeFingerprint = "fp_v1";
          rqStore.writeBoardOps(rqProj, "步数误标自愈验证", mOps0);
          assert.equal(rqStore.readBoardOps(rqProj, "步数误标自愈验证").wakeFingerprint, "fp_v1", "wakeFingerprint must persist across readBoardOps");

          // 1st failed launch -> sets lastManagerWakeAt cooldown immediately so next cycle does NOT retry
          await mgrSup.runCycle({ force: false });
          assert.equal(mgrLaunchAttempts, 1);
          const mOps1 = rqStore.readBoardOps(rqProj, "步数误标自愈验证");
          assert.equal(mOps1.managerWakeFailCount, 1);
          assert.ok(mOps1.lastManagerWakeAt > 0, "failed wakeManager must set cooldown timestamp immediately");
          await mgrSup.runCycle({ force: false });
          assert.equal(mgrLaunchAttempts, 1, "must NOT repeatedly steal focus on consecutive poll cycles after failure");

          // 2nd failed launch after cooldown expires -> circuit-breaker pauses auto-wakeup and emits mgrfail card
          mOps1.lastManagerWakeAt = Date.now() - 1_000_000;
          rqStore.writeBoardOps(rqProj, "步数误标自愈验证", mOps1);
          await mgrSup.runCycle({ force: false });
          assert.equal(mgrLaunchAttempts, 2);
          const mOps2 = rqStore.readBoardOps(rqProj, "步数误标自愈验证");
          assert.equal(mOps2.managerWakeFailCount, 2);
          assert.equal(mOps2.managerCapEscalated, true);
          assert.ok(rqStore.readCards().some((c) => String(c.dedupKey || "").startsWith("mgrfail:")));

          // 9) USER_KEYBOARD_ACTIVE is a polite defer: zero failCount bump, zero cooldown penalty, and runCycle skips when keyboard_active=true
          const kbOps = rqStore.readBoardOps(rqProj, "步数误标自愈验证");
          kbOps.managerWakeFailCount = 0;
          kbOps.managerCapEscalated = false;
          kbOps.managerWakeups = 0;
          kbOps.lastManagerWakeAt = 0;
          rqStore.writeBoardOps(rqProj, "步数误标自愈验证", kbOps);
          let kbActiveNow = true;
          const kbSup = new SwarmSupervisor({
            homeDir: rqHome,
            axConfigPath: path.join(rqHome, "no-ax.json"),
            supervisorConfigPath: path.join(rqHome, "kb-supervisor.json"),
            ignoreTempProjects: false,
            listBoardsFn: () => [{ swarm: "步数误标自愈验证", project: rqProj, label: "步数误标自愈验证" }],
            openStoreFn: async () => rqBoard,
            launchManagerFn: async () => ({ ok: false, code: "USER_KEYBOARD_ACTIVE", message: "Keyboard active" }),
            bridgeClient: {
              baseUrl: "http://127.0.0.1:56433",
              health: async () => ({ ok: true, authorized: true, launcher_lock_active: false, external_supervisor_active: true }),
              listSidebar: async () => ({ ok: true, sidebar_partial: false, user_interacting: kbActiveNow, keyboard_active: kbActiveNow, idle_seconds: 1.2, entries: [] }),
            },
          });
          kbSup.config.enabled = true;
          kbSup.config.managerIdleWaitSec = 0;
          const skipRes = await kbSup.runCycle({ force: false });
          assert.equal(skipRes.skipped, "user_keyboard_active", "runCycle must defer cleanly when keyboard_active=true");

          kbActiveNow = false;
          const wakeDef = await kbSup.wakeManagerForBoard(rqProj, "步数误标自愈验证", { force: false });
          assert.equal(wakeDef.code, "USER_KEYBOARD_ACTIVE");
          const kbOpsAfter = rqStore.readBoardOps(rqProj, "步数误标自愈验证");
          assert.equal(kbOpsAfter.managerWakeFailCount, 0, "USER_KEYBOARD_ACTIVE must NOT increment managerWakeFailCount");
          assert.equal(kbOpsAfter.lastManagerWakeAt, 0, "USER_KEYBOARD_ACTIVE must NOT impose 15m failure cooldown");
        } finally {
          fs.rmSync(rqProj, { recursive: true, force: true });
          fs.rmSync(rqHome, { recursive: true, force: true });
        }
      }

      // Prompt enforcement: CLI worker & closeout prompts forbid view_file, include review gate when requireReview=true, and document swarmctl msg
      const wPrompt = buildWorkerLaunchPrompt({ name: "demo-w1", role: "worker", project: "/tmp/p", swarm: "demo", mode: "cli", requireReview: true });
      assert.match(wPrompt, /严禁调用内置 `view_file`/);
      assert.match(wPrompt, /gbatch image/);
      assert.match(wPrompt, /--status todo/);
      assert.match(wPrompt, /--review PASS --review-ref/);
      assert.match(wPrompt, /swarmctl msg/);
      const mPrompt = buildManagerCloseoutPrompt({ name: "demo-mgr-1", project: "/tmp/p", swarm: "demo" });
      assert.match(mPrompt, /禁止调用内置 `view_file`/);
      assert.match(mPrompt, /gbatch image/);
    } finally {
      fs.rmSync(regProj, { recursive: true, force: true });
      fs.rmSync(regHome, { recursive: true, force: true });
    }
  }

  console.log("supervisor tests passed");
} finally {
  if (prevHome === undefined) delete process.env.SWARM_MCP_HOME;
  else process.env.SWARM_MCP_HOME = prevHome;
  if (prevNoWatcher === undefined) delete process.env.SWARM_NO_WATCHER;
  else process.env.SWARM_NO_WATCHER = prevNoWatcher;
  if (prevLauncherBin === undefined) delete process.env.SWARM_LAUNCHER_BIN;
  else process.env.SWARM_LAUNCHER_BIN = prevLauncherBin;
  if (prevBridgeUrl === undefined) delete process.env.SWARM_AX_BRIDGE_URL;
  else process.env.SWARM_AX_BRIDGE_URL = prevBridgeUrl;
  fs.rmSync(tmpHome, { recursive: true, force: true });
  fs.rmSync(tmpProj, { recursive: true, force: true });
}
