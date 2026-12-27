// Comprehensive regression tests for Supervisor state machine, phases, coordinator, AxBridgeClient,
// CaseStore, swarmctl duplicate-done guard, and Dashboard 0-Worker unstarted badge.

import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {
  AxBridgeClient,
  SupervisorCaseStore,
  SwarmSupervisor,
  boardKey,
} from "../src/supervisor.js";
import { atomicWriteJson } from "../src/supervisor/case_store.js";
import { saveSupervisorOverride } from "../src/supervisor/config.js";
import { createDashboardServer } from "../src/dashboard.js";
import { parseLaunchCliArgs, runLaunchCli } from "../src/launch_cli.js";
import { runSwarmCtl, runnableTasks } from "../src/swarmctl.js";
import { openBoard } from "../src/store.js";

const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-b2-sm-"));
const prevHome = process.env.SWARM_MCP_HOME;
const prevNoWatcher = process.env.SWARM_NO_WATCHER;
const prevLauncherBin = process.env.SWARM_LAUNCHER_BIN;
const prevBridgeUrl = process.env.SWARM_AX_BRIDGE_URL;
const prevNoDash = process.env.SWARM_NO_DASHBOARD;
const prevNoNotify = process.env.SWARM_NO_NOTIFY;

process.env.SWARM_MCP_HOME = path.join(tmpRoot, "default-home");
process.env.SWARM_NO_WATCHER = "1";
process.env.SWARM_NO_DASHBOARD = "1";
process.env.SWARM_NO_NOTIFY = "1";
process.env.SWARM_LAUNCHER_BIN = "/nonexistent-swarm-test-launcher";
process.env.SWARM_AX_BRIDGE_URL = "http://127.0.0.1:1";

function mkEnv(tag) {
  const dir = path.join(tmpRoot, tag);
  const home = path.join(dir, "home");
  const proj = path.join(dir, "proj");
  fs.mkdirSync(home, { recursive: true });
  fs.mkdirSync(proj, { recursive: true });
  return { home, proj };
}

const claimedTokens = new Map();

function flagVal(args, name) {
  for (let i = 0; i < args.length; i++) {
    if (args[i] === `--${name}` && i + 1 < args.length) return args[i + 1];
    if (args[i].startsWith(`--${name}=`)) return args[i].slice(name.length + 3);
  }
  return "";
}

async function ctl(args, stdinText = null) {
  const cmd = args[0];
  const finalArgs = [...args];
  const hasExplicitToken = finalArgs.some((a) => a === "--claim-token" || a.startsWith("--claim-token=") || a === "--token" || a.startsWith("--token="));
  const proj = flagVal(finalArgs, "project");
  const sw = flagVal(finalArgs, "swarm") || "default";
  const ag = flagVal(finalArgs, "agent");
  const tid = flagVal(finalArgs, "task") || flagVal(finalArgs, "id");
  if (!hasExplicitToken && ["lock", "unlock", "progress", "done", "update"].includes(cmd)) {
    const tok = claimedTokens.get(`${proj}|${sw}|${ag}|${tid}`) || (!tid ? claimedTokens.get(`${proj}|${sw}|${ag}|*`) : null);
    if (tok) finalArgs.push("--claim-token", tok);
  }
  let out = "";
  let err = "";
  const code = await runSwarmCtl(finalArgs, {
    stdout: { write: (s) => { out += s; } },
    stderr: { write: (s) => { err += s; } },
    stdinText,
  });
  if (cmd === "claim" && code === 0) {
    const mTok = out.match(/ClaimToken\s*:\s*([a-f0-9]+)/i);
    const mTask = out.match(/TASK #(\d+)/);
    if (mTok && mTask) {
      claimedTokens.set(`${proj}|${sw}|${ag}|${mTask[1]}`, mTok[1]);
      claimedTokens.set(`${proj}|${sw}|${ag}|*`, mTok[1]);
    }
  } else if ((cmd === "done" || cmd === "update") && code === 0 && tid) {
    claimedTokens.delete(`${proj}|${sw}|${ag}|${tid}`);
    claimedTokens.delete(`${proj}|${sw}|${ag}|*`);
  }
  return { code, out, err };
}

try {
  // -------------------------------------------------------------------------
  // 1. atomicWriteJson same-ms safety, boardKey backward-compat, AxBridgeClient 401 retry
  // -------------------------------------------------------------------------
  {
    const { home } = mkEnv("t1-store-ax");
    assert.equal(boardKey("/Users/demo/Projects/demo-app", "错误与视觉统一重构"), "demo-app__错误与视觉统一重构");
    assert.equal(boardKey("/Users/demo/Projects/sample-proj", "主线交付"), "sample-proj__主线交付");

    const targetFile = path.join(home, "ops", "concurrent.json");
    for (let i = 0; i < 30; i++) {
      atomicWriteJson(targetFile, { seq: i, ts: Date.now() });
    }
    const parsed = JSON.parse(fs.readFileSync(targetFile, "utf8"));
    assert.equal(parsed.seq, 29);
    const leftovers = fs.readdirSync(path.join(home, "ops")).filter((f) => f.endsWith(".tmp"));
    assert.equal(leftovers.length, 0, "atomicWriteJson must leave zero .tmp files behind");

    // AxBridgeClient 401 -> re-reads token file once and retries seamlessly
    const tokFile = path.join(home, "ax-bridge.token");
    fs.writeFileSync(tokFile, "stale-token-v1", "utf8");
    const seenAuth = [];
    const client = new AxBridgeClient({
      baseUrl: "http://127.0.0.1:56433",
      tokenPath: tokFile,
      fetchFn: async (_url, init) => {
        seenAuth.push(init.headers.authorization);
        if (seenAuth.length === 1) {
          // Simulate GeminiAXBridge restart rotating token on disk
          fs.writeFileSync(tokFile, "fresh-token-v2", "utf8");
          return { status: 401, json: async () => ({ ok: false, error: "unauthorized" }) };
        }
        return { status: 200, json: async () => ({ ok: true, entries: [] }) };
      },
    });
    const sbRes = await client.listSidebar({ allowScroll: false });
    assert.equal(sbRes.ok, true, "AxBridgeClient must recover from 401 by re-reading token file once");
    assert.deepEqual(seenAuth, ["Bearer stale-token-v1", "Bearer fresh-token-v2"]);

    // Persistent 401 must retry at most once (no infinite loop)
    let authAttempts = 0;
    const clientFail = new AxBridgeClient({
      baseUrl: "http://127.0.0.1:56433",
      tokenPath: tokFile,
      fetchFn: async () => {
        authAttempts++;
        return { status: 401, json: async () => ({ ok: false, error: "unauthorized" }) };
      },
    });
    const failRes = await clientFail.listSidebar();
    assert.equal(failRes.status, 401);
    assert.equal(authAttempts, 2, "AxBridgeClient must stop after 1 retry on persistent 401");
  }

  // -------------------------------------------------------------------------
  // 2. P0-2: Off-screen mappedId deep-scroll -> persists ID & inspects without livelock,
  //    sidebarPartial doesn't permanently skip, existing missing: card respects cooldown,
  //    and parallel streaming chat doesn't block missing-worker handover
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t2-offscreen");
    const store = await openBoard("离屏救援", proj);
    const oldIso = new Date(Date.now() - 35 * 60_000).toISOString();
    await store.update((st) => {
      st.goal = "Test offscreen deep-scroll recovery";
      st.project = proj;
      st.agents["离屏救援-w1"] = { name: "离屏救援-w1", role: "worker", status: "online", lastSeen: oldIso };
      st.agents["离屏救援-w2"] = { name: "离屏救援-w2", role: "worker", status: "online", lastSeen: oldIso };
      st.tasks.push(
        { id: 1, title: "离屏停流任务", status: "in_progress", assignee: "离屏救援-w1", dependsOn: [], claimedAt: oldIso, updatedAt: oldIso },
        { id: 2, title: "并行在跑任务", status: "in_progress", assignee: "离屏救援-w2", dependsOn: [], claimedAt: oldIso, updatedAt: oldIso },
      );
    });

    const caseStore = new SupervisorCaseStore(home);
    const ops0 = caseStore.readBoardOps(proj, "离屏救援");
    ops0.conversationIdByAgent["离屏救援-w1"] = "conv-offscreen-w1";
    ops0.conversationIdByAgent["离屏救援-w2"] = "conv-streaming-w2";
    caseStore.writeBoardOps(proj, "离屏救援", ops0);

    let deepScrollCalls = 0;
    const inspectedCalls = [];
    const sentReplies = [];
    const supervisor = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "离屏救援", project: proj, label: "离屏救援" }],
      openStoreFn: async () => store,
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async ({ allowScroll = false } = {}) => {
          if (allowScroll) {
            deepScrollCalls++;
            return {
              ok: true,
              sidebar_partial: false,
              user_interacting: false,
              idle_seconds: 60,
              entries: [
                { id: "conv-streaming-w2", title: "离屏救援-w2", is_in_progress: true, is_ready: false },
                { id: "conv-offscreen-w1", title: "离屏救援-w1", is_in_progress: false, is_ready: false },
              ],
            };
          }
          // Page 1 is partial and only shows w2; w1 is offscreen
          return {
            ok: true,
            sidebar_partial: true,
            user_interacting: false,
            idle_seconds: 60,
            entries: [
              { id: "conv-streaming-w2", title: "离屏救援-w2", is_in_progress: true, is_ready: false },
            ],
          };
        },
        inspectChat: async (req) => {
          inspectedCalls.push(req);
          return {
            ok: true,
            is_streaming: false,
            has_composer: true,
            composer_draft_empty: true,
            last_assistant_reply: "执行工具时发生 REMOTE_TOOL_DEVICE_UNREACHABLE: Client stream disconnected",
            error_banner: "",
          };
        },
        sendReply: async (req) => {
          sentReplies.push(req);
          return { ok: true, sent: true };
        },
      },
    });

    // 3 consecutive partial misses trigger deep scroll (no permanent sidebarPartial skip!),
    // finds stopped conv-offscreen-w1 and IMMEDIATELY inspects + resumes in that SAME cycle (zero livelock!)
    await supervisor.runCycle({ force: false });
    await supervisor.runCycle({ force: false });
    assert.equal(deepScrollCalls, 0);
    const r3 = await supervisor.runCycle({ force: false });
    assert.equal(deepScrollCalls, 1, "3rd partial cycle must run deep scroll instead of permanently skipping");
    assert.equal(inspectedCalls.length, 1, "must inspect found offscreen stopped worker in the SAME cycle (no livelock)");
    assert.equal(inspectedCalls[0].conversationId, "conv-offscreen-w1");
    assert.equal(inspectedCalls[0].allowScroll, true, "offscreen worker inspection must pass allowScroll=true");
    assert.equal(sentReplies.length, 1, "must send resume reply immediately");
    assert.equal(r3.acted, true);

    // Next cycle is in cooldown -> 0 additional deep scrolls
    await supervisor.runCycle({ force: false });
    assert.equal(deepScrollCalls, 1, "must not repeat deep scroll during cooldown");

    // 2b: Truly vanished worker with parallel streaming chat on same board -> allowed to handover (not blocked by boardHasStreamingChat)
    // and once missing card exists, subsequent ticks do NOT deep-scroll storm every 15s!
    const store2 = await openBoard("失联并行", proj);
    await store2.update((st) => {
      st.goal = "Missing worker with streaming sibling";
      st.project = proj;
      st.agents["失联并行-w1"] = { name: "失联并行-w1", role: "worker", status: "online", lastSeen: oldIso };
      st.agents["失联并行-w2"] = { name: "失联并行-w2", role: "worker", status: "online", lastSeen: oldIso };
      st.tasks.push(
        { id: 1, title: "真失联任务", status: "in_progress", assignee: "失联并行-w1", dependsOn: [], claimedAt: oldIso, updatedAt: oldIso },
        { id: 2, title: "在跑兄弟任务", status: "in_progress", assignee: "失联并行-w2", dependsOn: [], claimedAt: oldIso, updatedAt: oldIso },
      );
    });
    let vanishedDeepCalls = 0;
    const vanishedLaunches = [];
    const supervisor2 = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "失联并行", project: proj, label: "失联并行" }],
      openStoreFn: async () => store2,
      launchFn: async (opts) => {
        vanishedLaunches.push(opts.workers[0].name);
        return { ok: false, code: "MOCK_FAIL", results: [] };
      },
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async ({ allowScroll = false } = {}) => {
          if (allowScroll) vanishedDeepCalls++;
          return {
            ok: true,
            sidebar_partial: false,
            user_interacting: false,
            idle_seconds: 60,
            entries: [{ id: "conv-sib-w2", title: "失联并行-w2", is_in_progress: true, is_ready: false }],
          };
        },
        inspectChat: async () => ({ ok: true, is_streaming: false }),
      },
    });
    await supervisor2.runCycle({ force: false });
    await supervisor2.runCycle({ force: false });
    await supervisor2.runCycle({ force: false });
    assert.equal(vanishedDeepCalls, 1);
    assert.equal(vanishedLaunches.length, 1, "parallel streaming sibling must NOT block missing-worker handover");
    assert.ok(supervisor2.store.readCards().some((c) => String(c.dedupKey || "").startsWith("missing:")));

    // Even after aging lastActionAt past taskCooldownSec, active missing: card prevents deep-scroll storm until cardReinspectIntervalSec!
    const cf = supervisor2.store.readTaskCase(proj, "失联并行", 1);
    supervisor2.store.writeTaskCase(proj, "失联并行", 1, { ...cf, lastActionAt: Date.now() - 200_000 });
    await supervisor2.runCycle({ force: false });
    await supervisor2.runCycle({ force: false });
    await supervisor2.runCycle({ force: false });
    assert.equal(vanishedDeepCalls, 1, "active missing: card must suppress repeated 18s deep-scroll storms");
  }

  // -------------------------------------------------------------------------
  // 3. P0-1: Homonym guard no longer silently skips stopped worker matched by title
  //    while sibling streams + persists verified conversationId
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t3-homonym");
    const store = await openBoard("同看板并行", proj);
    const oldIso = new Date(Date.now() - 15 * 60_000).toISOString();
    await store.update((st) => {
      st.goal = "Parallel workers";
      st.project = proj;
      st.agents["同看板并行-w1"] = { name: "同看板并行-w1", role: "worker", status: "online", lastSeen: oldIso };
      st.agents["同看板并行-w2"] = { name: "同看板并行-w2", role: "worker", status: "online", lastSeen: oldIso };
      st.tasks.push(
        { id: 1, title: "在跑任务", status: "in_progress", assignee: "同看板并行-w1", dependsOn: [], updatedAt: oldIso },
        { id: 2, title: "停流无蓝点任务", status: "in_progress", assignee: "同看板并行-w2", dependsOn: [], updatedAt: oldIso },
      );
    });
    const sent = [];
    const supervisor = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "同看板并行", project: proj, label: "同看板并行" }],
      openStoreFn: async () => store,
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({
          ok: true,
          user_interacting: false,
          idle_seconds: 60,
          entries: [
            { id: "conv-w1", title: "同看板并行-w1", is_in_progress: true, is_ready: false },
            { id: "conv-w2", title: "同看板并行-w2", is_in_progress: false, is_ready: false },
          ],
        }),
        inspectChat: async () => ({
          ok: true,
          is_streaming: false,
          has_composer: true,
          composer_draft_empty: true,
          last_user_message: "同看板并行-w2 处理 #2",
          last_assistant_reply: "网络连接已中断，请回复继续",
          error_banner: "",
        }),
        sendReply: async (r) => {
          sent.push(r);
          return { ok: true };
        },
      },
    });
    await supervisor.runCycle({ force: false }); // seed stoppedFirstSeen
    for (const k of supervisor.stoppedFirstSeen.keys()) supervisor.stoppedFirstSeen.set(k, Date.now() - 60_000);
    const res = await supervisor.runCycle({ force: false });
    assert.equal(res.acted, true, "stopped worker matched by title must NOT be silently skipped while sibling streams");
    assert.equal(sent.length, 1);
    assert.equal(sent[0].conversationId, "conv-w2");
    const opsAfter = supervisor.store.readBoardOps(proj, "同看板并行");
    assert.equal(opsAfter.conversationIdByAgent["同看板并行-w2"], "conv-w2", "verified idle title match must persist conversationId");
  }

  // -------------------------------------------------------------------------
  // 4. P0-5: composer_ready=false logs has_composer & composer_draft_empty,
  //    tracks consecutiveDeferCount, escalates at cap (3), resets on progress
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t4-defer-cap");
    const store = await openBoard("暂缓上限", proj);
    const oldIso = new Date(Date.now() - 10 * 60_000).toISOString();
    await store.update((st) => {
      st.goal = "Test consecutiveDeferCount escalation";
      st.project = proj;
      st.agents["暂缓上限-w1"] = { name: "暂缓上限-w1", role: "worker", status: "online", lastSeen: oldIso };
      st.tasks.push({ id: 5, title: "无输入框卡死", status: "in_progress", assignee: "暂缓上限-w1", dependsOn: [], updatedAt: oldIso });
    });
    const supervisor = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "暂缓上限", project: proj, label: "暂缓上限" }],
      openStoreFn: async () => store,
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({
          ok: true,
          user_interacting: false,
          idle_seconds: 60,
          entries: [{ id: "c-w1", title: "暂缓上限-w1", is_in_progress: false, is_ready: true }],
        }),
        inspectChat: async () => ({
          ok: true,
          is_streaming: false,
          has_composer: false,
          composer_draft_empty: true,
          last_assistant_reply: "working...",
          error_banner: "",
        }),
      },
    });

    // Defer 1
    const r1 = await supervisor.runCycle({ force: true });
    assert.equal(r1.acted, false, "defer_wait is a non-UI action and must not set acted=true");
    const cf1 = supervisor.store.readTaskCase(proj, "暂缓上限", 5);
    assert.equal(cf1.consecutiveDeferCount, 1);
    const inspectedNote = cf1.chronicle.find((c) => c.kind === "inspected")?.note || "";
    assert.match(inspectedNote, /has_composer=false/);
    assert.match(inspectedNote, /composer_draft_empty=true/);
    assert.equal(supervisor.store.readCards().length, 0);

    // Defer 2
    await supervisor.runCycle({ force: true });
    assert.equal(supervisor.store.readTaskCase(proj, "暂缓上限", 5).consecutiveDeferCount, 2);
    assert.equal(supervisor.store.readCards().length, 0);

    // Defer 3 -> reaches MAX_CONSECUTIVE_DEFERS_PER_TASK (3) -> escalates human card!
    await supervisor.runCycle({ force: true });
    assert.equal(supervisor.store.readTaskCase(proj, "暂缓上限", 5).consecutiveDeferCount, 3);
    const cards = supervisor.store.readCards();
    assert.equal(cards.length, 1, "3rd consecutive defer must escalate a human card");
    assert.match(cards[0].summary, /has_composer=false/);
    assert.match(cards[0].summary, /composer_draft_empty=true/);

    // Progress resets consecutiveDeferCount to 0
    await store.update((st) => {
      st.tasks[0].progressAt = new Date().toISOString();
    });
    await supervisor.runCycle({ force: false });
    assert.equal(supervisor.store.readTaskCase(proj, "暂缓上限", 5).consecutiveDeferCount, 0, "fresh progress must reset consecutiveDeferCount");
  }

  // -------------------------------------------------------------------------
  // 5. P0-6: globalActive === maxGlobalWorkers allows 1-for-1 handover +
  //    unmanaged/stale boards do NOT eat global worker slots
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t5-slots");
    saveSupervisorOverride({ maxGlobalWorkers: 2 }, path.join(home, "supervisor-config.json"));
    const managedStore = await openBoard("托管看板", proj);
    const ignoredStore = await openBoard("忽略看板", proj);
    const staleStore = await openBoard("陈旧看板", proj);

    const recentOldIso = new Date(Date.now() - 40 * 60_000).toISOString();
    const veryOldIso = new Date(Date.now() - 10 * 3600_000).toISOString();

    await managedStore.update((st) => {
      st.goal = "Managed";
      st.project = proj;
      st.agents["托管看板-w1"] = { name: "托管看板-w1", role: "worker", status: "online", lastSeen: recentOldIso };
      st.agents["托管看板-w2"] = { name: "托管看板-w2", role: "worker", status: "online", lastSeen: recentOldIso };
      st.tasks.push(
        { id: 1, title: "活跃任务", status: "in_progress", assignee: "托管看板-w1", dependsOn: [], updatedAt: recentOldIso },
        { id: 2, title: "体检超时任务", status: "in_progress", assignee: "托管看板-w2", dependsOn: [], updatedAt: recentOldIso },
      );
    });
    await ignoredStore.update((st) => {
      st.goal = "Ignored";
      st.project = proj;
      st.agents["忽略看板-w1"] = { name: "忽略看板-w1", role: "worker", status: "online", lastSeen: recentOldIso };
      for (let i = 1; i <= 4; i++) {
        st.tasks.push({ id: i, title: `Ign ${i}`, status: "in_progress", assignee: `忽略看板-w${i}`, dependsOn: [], updatedAt: recentOldIso });
      }
    });
    await staleStore.update((st) => {
      st.goal = "Stale";
      st.project = proj;
      st.createdAt = veryOldIso;
      st.agents["陈旧看板-w1"] = { name: "陈旧看板-w1", role: "worker", status: "online", lastSeen: veryOldIso };
      st.tasks.push({ id: 1, title: "Old", status: "in_progress", assignee: "陈旧看板-w1", dependsOn: [], updatedAt: veryOldIso });
    });

    const storeMap = { 托管看板: managedStore, 忽略看板: ignoredStore, 陈旧看板: staleStore };
    const launched = [];
    const supervisor = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [
        { swarm: "托管看板", project: proj, label: "托管看板" },
        { swarm: "忽略看板", project: proj, label: "忽略看板" },
        { swarm: "陈旧看板", project: proj, label: "陈旧看板" },
      ],
      openStoreFn: async (sw) => storeMap[sw],
      launchFn: async (opts) => {
        launched.push(opts.workers[0].name);
        return { ok: true, code: "OK", results: [{ name: opts.workers[0].name, submitted: true }] };
      },
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({
          ok: true,
          user_interacting: false,
          idle_seconds: 60,
          entries: [
            { id: "c-m1", title: "托管看板-w1", is_in_progress: true, is_ready: false },
            { id: "c-m2", title: "托管看板-w2", is_in_progress: false, is_ready: false },
          ],
        }),
        inspectChat: async () => ({ ok: false, status: 503, error: "scan_queue_timeout" }),
      },
    });
    supervisor.setBoardManaged(proj, "忽略看板", false);

    const res = await supervisor.runCycle({ force: true });
    assert.equal(supervisor.lastSlots.globalActive, 2, "ignored & >6h stale boards must NOT eat global worker slots");
    assert.equal(res.acted, true, "globalActive === maxGlobalWorkers (2 === 2) must STILL allow 1-for-1 replacement handover");
    assert.deepEqual(launched, ["托管看板-w3"]);
  }

  // -------------------------------------------------------------------------
  // 6. P0-7: Non-UI defer_wait & active escalated card do NOT starve downstream tasks or Phase B
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t6-no-starve");
    const store = await openBoard("不饿死下游", proj);
    const oldIso = new Date(Date.now() - 10 * 60_000).toISOString();
    await store.update((st) => {
      st.goal = "Multi-task non-starvation";
      st.project = proj;
      st.agents["不饿死下游-w1"] = { name: "不饿死下游-w1", role: "worker", status: "online", lastSeen: oldIso };
      st.agents["不饿死下游-w2"] = { name: "不饿死下游-w2", role: "worker", status: "online", lastSeen: oldIso };
      st.agents["不饿死下游-w3"] = { name: "不饿死下游-w3", role: "worker", status: "online", lastSeen: oldIso };
      st.tasks.push(
        { id: 1, title: "暂缓任务", status: "in_progress", assignee: "不饿死下游-w1", dependsOn: [], updatedAt: oldIso },
        { id: 2, title: "已有批示卡任务", status: "in_progress", assignee: "不饿死下游-w2", dependsOn: [], updatedAt: oldIso },
        { id: 3, title: "需续跑任务", status: "in_progress", assignee: "不饿死下游-w3", dependsOn: [], updatedAt: oldIso },
        { id: 4, title: "可领波次任务", status: "todo", assignee: null, dependsOn: [], updatedAt: oldIso },
      );
    });

    const inspectedIds = [];
    const resumedIds = [];
    const waveLaunched = [];
    const supervisor = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "不饿死下游", project: proj, label: "不饿死下游" }],
      openStoreFn: async () => store,
      launchFn: async (opts) => {
        waveLaunched.push(opts.workers[0].name);
        return { ok: true, code: "OK", results: [{ name: opts.workers[0].name, submitted: true }] };
      },
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({
          ok: true,
          user_interacting: false,
          idle_seconds: 60,
          entries: [
            { id: "c1", title: "不饿死下游-w1", is_in_progress: false, is_ready: true },
            { id: "c2", title: "不饿死下游-w2", is_in_progress: false, is_ready: true },
            { id: "c3", title: "不饿死下游-w3", is_in_progress: false, is_ready: true },
          ],
        }),
        inspectChat: async ({ conversationId }) => {
          inspectedIds.push(conversationId);
          if (conversationId === "c1") {
            return { ok: true, is_streaming: false, has_composer: false, composer_draft_empty: true, last_assistant_reply: "busy" };
          }
          return { ok: true, is_streaming: false, has_composer: true, composer_draft_empty: true, last_assistant_reply: "Client stream disconnected" };
        },
        sendReply: async ({ conversationId }) => {
          resumedIds.push(conversationId);
          return { ok: true };
        },
      },
    });
    // Pre-create an unresolved escalation card for Task #2
    supervisor.store.upsertCard({
      dedupKey: `ai:${boardKey(proj, "不饿死下游")}#2@不饿死下游-w2`,
      swarm: "不饿死下游",
      project: proj,
      taskId: 2,
      assignee: "不饿死下游-w2",
      title: "等待人工确认",
    });

    const r = await supervisor.runCycle({ force: false });
    assert.equal(r.acted, true);
    assert.deepEqual(inspectedIds, ["c1", "c3"], "Task #2 with active unresolved card must skip inspectChat; Task #1 defer must NOT starve Task #3");
    assert.deepEqual(resumedIds, ["c3"], "Task #3 must be resumed in the same cycle");
    assert.deepEqual(waveLaunched, ["不饿死下游-w4"], "Phase B wave relay must NOT be starved by Task #1 defer or Task #2 card");
    assert.equal(r.uiActionsTaken, 2);
  }

  // -------------------------------------------------------------------------
  // 7. P0-9 & P1-4: Handover claim-steal reservation, USER_KEYBOARD_ACTIVE rollback,
  //    LAUNCHER_TIMEOUT ghost reconciliation, poisoned_session canLaunchForeground check
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t7-handover");
    const store = await openBoard("交接保护", proj);
    const oldIso = new Date(Date.now() - 15 * 60_000).toISOString();
    await store.update((st) => {
      st.goal = "Handover atomicity";
      st.project = proj;
      st.agents["交接保护-w1"] = { name: "交接保护-w1", role: "worker", status: "online", lastSeen: oldIso };
      st.tasks.push({
        id: 1,
        title: "关键交接任务",
        status: "in_progress",
        assignee: "交接保护-w1",
        dependsOn: [],
        progressAt: oldIso,
        updatedAt: oldIso,
      });
      st.locks["src/critical.js"] = { by: "交接保护-w1", taskId: 1, at: oldIso };
    });

    // 7a. USER_KEYBOARD_ACTIVE rolls back status, assignee, progressAt, and locks cleanly!
    let mode = "kb_active";
    const supervisor = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "交接保护", project: proj, label: "交接保护" }],
      openStoreFn: async () => store,
      launchFn: async (opts) => {
        // Verify reservation DURING launchFn prevents another worker from stealing #1!
        const midState = await store.view();
        assert.equal(midState.tasks[0].status, "todo");
        assert.equal(midState.tasks[0].assignee, opts.workers[0].name, "task must be pre-assigned to nextName during launch");
        assert.equal(midState.tasks[0].progressAt, null, "stale progressAt must be cleared during handover");
        assert.equal(runnableTasks(midState, "intruder-w9").length, 0, "other worker MUST NOT steal reserved handover task");
        assert.equal(runnableTasks(midState, opts.workers[0].name).length, 1, "intended nextName MUST be able to claim reserved task");

        if (mode === "kb_active") return { ok: false, code: "USER_KEYBOARD_ACTIVE", results: [] };
        if (mode === "timeout") return { ok: false, code: "LAUNCHER_TIMEOUT", message: "Launcher timed out", results: [] };
        return { ok: true, code: "OK", results: [{ name: opts.workers[0].name, conversationId: "conv-new-w" }] };
      },
    });

    const kbRes = await supervisor._launchHandoverWorker({ project: proj, swarm: "交接保护", taskId: 1, handoffBrief: "接力", reason: "测试" });
    assert.equal(kbRes.ok, false);
    assert.equal(kbRes.rolledBack, true);
    const afterKb = await store.view();
    assert.equal(afterKb.tasks[0].status, "in_progress", "USER_KEYBOARD_ACTIVE must restore original status");
    assert.equal(afterKb.tasks[0].assignee, "交接保护-w1", "USER_KEYBOARD_ACTIVE must restore original assignee");
    assert.equal(afterKb.tasks[0].progressAt, oldIso, "USER_KEYBOARD_ACTIVE must restore original progressAt");
    assert.ok(afterKb.locks["src/critical.js"], "USER_KEYBOARD_ACTIVE must restore released locks");

    // 7b. LAUNCHER_TIMEOUT records ghost worker in spawnedNames + pendingLaunches(timeout_uncertain) and leaves clean todo
    mode = "timeout";
    const toRes = await supervisor._launchHandoverWorker({ project: proj, swarm: "交接保护", taskId: 1, handoffBrief: "接力", reason: "测试超时" });
    assert.equal(toRes.ok, false);
    assert.equal(toRes.ghostTracked, true);
    const opsAfterTo = supervisor.store.readBoardOps(proj, "交接保护");
    assert.ok(opsAfterTo.spawnedNames.includes("交接保护-w2"), "timeout ghost must be tracked in spawnedNames");
    assert.ok(
      opsAfterTo.pendingLaunches.some((p) => p.name === "交接保护-w2" && p.status === "timeout_uncertain"),
      "timeout ghost must be tracked in pendingLaunches with status=timeout_uncertain",
    );
    const afterTo = await store.view();
    assert.equal(afterTo.tasks[0].status, "todo");
    assert.equal(afterTo.tasks[0].assignee, null, "failed timeout launch must clear reservation to clean unassigned todo");

    // 7c. Successful handover keeps reservation for next fresh name (w3, never reusing ghost w2!)
    await store.update((st) => {
      st.tasks[0].status = "in_progress";
      st.tasks[0].assignee = "交接保护-w1";
      st.locks["src/critical.js"] = { by: "交接保护-w1", taskId: 1, at: oldIso };
    });
    mode = "ok";
    const okRes = await supervisor._launchHandoverWorker({ project: proj, swarm: "交接保护", taskId: 1, handoffBrief: "接力", reason: "正式接力" });
    assert.equal(okRes.ok, true);
    assert.equal(okRes.workerName, "交接保护-w3", "must skip ghost-tracked w2 and pick w3");
    const afterOk = await store.view();
    assert.equal(afterOk.tasks[0].status, "todo");
    assert.equal(afterOk.tasks[0].assignee, "交接保护-w3", "successful handover keeps reservation for w3 against TOCTOU steal");
    assert.equal(afterOk.locks["src/critical.js"], undefined);

    // 7d. P1-4: poisoned_session must check canLaunchForeground before launching!
    await store.update((st) => {
      st.tasks[0].status = "in_progress";
      st.tasks[0].assignee = "交接保护-w3";
      st.tasks[0].updatedAt = oldIso;
    });
    let poisonLaunchCalls = 0;
    const poisonSupervisor = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "交接保护", project: proj, label: "交接保护" }],
      openStoreFn: async () => store,
      launchFn: async () => {
        poisonLaunchCalls++;
        return { ok: true, results: [{ name: "交接保护-w4" }] };
      },
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({
          ok: true,
          user_interacting: false,
          idle_seconds: 1, // user active -> canLaunchForeground = false!
          entries: [{ id: "conv-new-w", title: "交接保护-w3", is_in_progress: false, is_ready: true }],
        }),
        inspectChat: async () => ({
          ok: true,
          is_streaming: false,
          has_composer: true,
          composer_draft_empty: true,
          last_assistant_reply: "POLICY_DECISION_DENY for policy: 3p_tool_sybill_policy",
          error_banner: "",
        }),
      },
    });
    await poisonSupervisor.runCycle({ force: false });
    assert.equal(poisonLaunchCalls, 0, "poisoned_session MUST NOT launch foreground window when canLaunchForeground === false");
    assert.ok(poisonSupervisor.foregroundBlockedSince > 0, "deferred poisoned handover must record foregroundBlockedSince");
    assert.equal(poisonSupervisor.store.readCards().some((c) => String(c.dedupKey || "").startsWith("poisoned:")), false, "must defer politely rather than escalating false repeat-poison card");
  }

  // -------------------------------------------------------------------------
  // 8. P1-8 & P1-10: wakeManagerForBoard sets launchBusy BEFORE async briefing ->
  //    concurrent double-click cannot launch two mgr-3 windows; managerNames never reuses mgr-1;
  //    manual wake updates lastManagerWakeFingerprint; 1st failure uses 120s backoff (not 900s)
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t8-mgr-lock");
    const store = await openBoard("收官防重", proj);
    const nowIso = new Date().toISOString();
    await store.update((st) => {
      st.goal = "Test concurrent manager wake";
      st.project = proj;
      st.agents["收官防重-w1"] = { name: "收官防重-w1", role: "worker", status: "offline", lastSeen: nowIso };
      st.tasks.push({ id: 1, title: "Done", status: "done", assignee: "收官防重-w1", dependsOn: [], updatedAt: nowIso });
    });

    const mgrLaunched = [];
    const supervisor = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "收官防重", project: proj, label: "收官防重" }],
      openStoreFn: async () => store,
      launchManagerFn: async (opts) => {
        mgrLaunched.push(opts.name);
        return { ok: true, code: "OK", results: [{ name: opts.name, submitted: true }] };
      },
    });
    // Make briefing synthesis slow (60ms) to expose any race before launchBusy!
    supervisor.synthesizeCloseoutBriefing = async () => {
      await new Promise((r) => setTimeout(r, 60));
      return "slow closeout briefing";
    };

    const [wA, wB] = await Promise.all([
      supervisor.wakeManagerForBoard(proj, "收官防重", { force: true }),
      supervisor.wakeManagerForBoard(proj, "收官防重", { force: true }),
    ]);
    assert.equal(wA.ok, true);
    assert.equal(wB.ok, false);
    assert.equal(wB.error, "launch_in_progress", "2nd concurrent wakeManagerForBoard must be rejected before async briefing");
    assert.deepEqual(mgrLaunched, ["收官防重-mgr-1"]);

    const ops1 = supervisor.store.readBoardOps(proj, "收官防重");
    assert.ok(ops1.lastManagerWakeFingerprint, "manual wakeManagerForBoard must update lastManagerWakeFingerprint");
    assert.ok(ops1.managerNames.includes("收官防重-mgr-1"));

    // Simulate wakeup budget reset -> must pick mgr-2 (NEVER reuse mgr-1!)
    ops1.managerWakeups = 0;
    ops1.lastManagerWakeAt = 0;
    supervisor.store.writeBoardOps(proj, "收官防重", ops1);
    const wC = await supervisor.wakeManagerForBoard(proj, "收官防重", { force: true });
    assert.equal(wC.ok, true);
    assert.equal(wC.managerName, "收官防重-mgr-2", "must never reuse -mgr-1 once recorded in ops.managerNames");

    // 1st real failure gets 120s exponential backoff (NOT 900s!)
    const failStore = await openBoard("退避验证", proj);
    await failStore.update((st) => {
      st.goal = "Manager backoff";
      st.project = proj;
      st.agents["退避验证-w1"] = { name: "退避验证-w1", role: "worker", status: "offline", lastSeen: nowIso };
      st.tasks.push({ id: 1, title: "Done", status: "done", assignee: "退避验证-w1", dependsOn: [], updatedAt: nowIso });
    });
    let attempts = 0;
    const backoffSupervisor = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "退避验证", project: proj, label: "退避验证" }],
      openStoreFn: async () => failStore,
      launchManagerFn: async () => {
        attempts++;
        if (attempts === 1) return { ok: false, code: "FRONTMOST_LOST", message: "lost focus" };
        return { ok: true, code: "OK", results: [{ name: "退避验证-mgr-1" }] };
      },
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({ ok: true, user_interacting: false, idle_seconds: 60, entries: [] }),
      },
    });
    backoffSupervisor.config.managerIdleWaitSec = 0;
    const fOps = backoffSupervisor.store.readBoardOps(proj, "退避验证");
    fOps.idleSince = Date.now() - 120_000;
    backoffSupervisor.store.writeBoardOps(proj, "退避验证", fOps);

    await backoffSupervisor.runCycle({ force: false }); // 1st failure
    assert.equal(attempts, 1);
    // 60s later (< 120s) -> still in backoff
    const fOps1 = backoffSupervisor.store.readBoardOps(proj, "退避验证");
    fOps1.lastManagerWakeAt = Date.now() - 60_000;
    backoffSupervisor.store.writeBoardOps(proj, "退避验证", fOps1);
    await backoffSupervisor.runCycle({ force: false });
    assert.equal(attempts, 1);
    // 130s later (>= 120s, STILL << 900s!) -> retries and succeeds!
    fOps1.lastManagerWakeAt = Date.now() - 130_000;
    backoffSupervisor.store.writeBoardOps(proj, "退避验证", fOps1);
    await backoffSupervisor.runCycle({ force: false });
    assert.equal(attempts, 2, "1st Manager failure must use 120s backoff rather than 900s penalty");
  }

  // -------------------------------------------------------------------------
  // 9. P1-6, P1-3, P1-9: wait_user_idle does NOT spam timeline when no board needs launch;
  //    pure-store Phase B runs even when canLaunchForeground === false (unassigns stale pre-assigned todo
  //    + releases orphaned lock even without taskId); in-flight Manager launch never starves Worker relay
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t9-idle-and-wave");
    const store = await openBoard("零噪音波次", proj);
    const oldIso = new Date(Date.now() - 15 * 60_000).toISOString();
    await store.update((st) => {
      st.goal = "Idle spam & pure-store wave relay";
      st.project = proj;
      st.agents["零噪音波次-w1"] = { name: "零噪音波次-w1", role: "worker", status: "online", lastSeen: oldIso };
      st.tasks.push({ id: 1, title: "在跑任务", status: "in_progress", assignee: "零噪音波次-w1", dependsOn: [], updatedAt: oldIso });
    });

    let idleSec = 2; // user typing -> canLaunchForeground = false
    const waveSpawned = [];
    const supervisor = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "零噪音波次", project: proj, label: "零噪音波次" }],
      openStoreFn: async () => store,
      launchFn: async (opts) => {
        waveSpawned.push(opts.workers[0].name);
        return { ok: true, code: "OK", results: [{ name: opts.workers[0].name, submitted: true }] };
      },
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({
          ok: true,
          user_interacting: false,
          idle_seconds: idleSec,
          entries: [{ id: "c-live", title: "零噪音波次-w1", is_in_progress: true, is_ready: false }],
        }),
      },
    });
    // Simulate prolonged typing while 0 boards need a foreground launch
    supervisor.foregroundBlockedSince = Date.now() - 10 * 60_000;
    await supervisor.runCycle({ force: false });
    const idleEvents = supervisor.store.readTimeline().filter((e) => e.kind === "wait_user_idle");
    assert.equal(idleEvents.length, 0, "wait_user_idle must NOT spam timeline when no board needs a foreground launch");
    assert.equal(supervisor.foregroundBlockedSince, 0, "foregroundBlockedSince must reset when nothing needs a launch");

    // Now add: 1 unassigned todo (#2) + 1 stale pre-assigned todo (#3 assigned to offline w2 holding an orphan lock WITHOUT taskId!)
    // + an in-flight Manager pendingLaunch (must NOT starve Worker wave relay!)
    await store.update((st) => {
      st.agents["零噪音波次-w2"] = { name: "零噪音波次-w2", role: "worker", status: "offline", lastSeen: oldIso };
      st.tasks.push(
        { id: 2, title: "普通可领", status: "todo", assignee: null, dependsOn: [], updatedAt: oldIso },
        { id: 3, title: "离线预指派", status: "todo", assignee: "零噪音波次-w2", dependsOn: [], updatedAt: oldIso },
      );
      st.locks["src/orphan-no-taskid.ts"] = { by: "零噪音波次-w2", at: oldIso }; // deliberately no taskId!
    });
    const wOps = supervisor.store.readBoardOps(proj, "零噪音波次");
    wOps.pendingLaunches = [{ name: "零噪音波次-mgr-1", at: Date.now(), role: "manager" }];
    supervisor.store.writeBoardOps(proj, "零噪音波次", wOps);

    // Run while canLaunchForeground === false (idleSec = 2):
    // Pure-store maintenance MUST unassign #3 (even though claimableByFresh > 0!) and release orphan lock without taskId!
    await supervisor.runCycle({ force: false });
    const stMid = await store.view();
    assert.equal(stMid.tasks.find((t) => t.id === 3).assignee, null, "stale pre-assigned todo must be unassigned even when claimableByFresh > 0 and canLaunchForeground === false");
    assert.equal(stMid.locks["src/orphan-no-taskid.ts"], undefined, "orphaned lock owned by dead agent without taskId must be released");
    assert.equal(waveSpawned.length, 0, "must not launch window while user is active");
    assert.equal(supervisor.skipStats.counts.wave_relay_wait_user_idle, 1, "must log distinct idle-defer reason instead of concurrency_cap");
    assert.ok(supervisor.foregroundBlockedSince > 0, "must track foregroundBlockedSince when a board genuinely wanted to launch");

    // Once user goes idle -> Manager pendingLaunch must NOT starve Worker wave relay!
    idleSec = 60;
    await supervisor.runCycle({ force: false });
    assert.deepEqual(waveSpawned, ["零噪音波次-w3"], "in-flight Manager launch must NOT starve Worker wave relay");
  }

  // -------------------------------------------------------------------------
  // 10. P1-10 nudgeCount cap, P1-1 callback 45s cooldown, P1-12 orphan release,
  //     P1-11 executeCardAction lock + ignoreKeyboardGuard, reloadConfig timer, Map pruning
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t10-misc");
    const store = await openBoard("催单上限", proj);
    const oldIso = new Date(Date.now() - 10 * 60_000).toISOString();
    await store.update((st) => {
      st.goal = "Nudge cap & misc checks";
      st.project = proj;
      st.agents["催单上限-w1"] = { name: "催单上限-w1", role: "worker", status: "online", lastSeen: oldIso };
      st.tasks.push(
        { id: 1, title: "反复催单任务", status: "in_progress", assignee: "催单上限-w1", dependsOn: [], updatedAt: oldIso },
        { id: 2, title: "无归属孤儿任务", status: "in_progress", assignee: null, dependsOn: [], updatedAt: oldIso },
      );
    });

    const nudges = [];
    const supervisor = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "催单上限", project: proj, label: "催单上限" }],
      openStoreFn: async () => store,
      launchFn: async () => ({ ok: false, code: "MOCK_NO_LAUNCH", results: [] }),
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({
          ok: true,
          user_interacting: false,
          idle_seconds: 60,
          entries: [{ id: "c-n1", title: "催单上限-w1", is_in_progress: false, is_ready: true }],
        }),
        inspectChat: async () => ({
          ok: true,
          is_streaming: false,
          has_composer: true,
          composer_draft_empty: true,
          last_assistant_reply: "已完成任务，进入空闲",
          error_banner: "",
        }),
        sendReply: async (r) => {
          nudges.push(r.text);
          return { ok: true };
        },
      },
    });
    supervisor.decideInterruptedTask = async () => ({ action: "mark_done_and_clear", reason: "漏结单", source: "rules" });

    // Cycle 1: releases null-assignee orphan #2 to todo (P1-12) AND sends nudge #1 on #1
    await supervisor.runCycle({ force: true });
    assert.equal((await store.view()).tasks.find((t) => t.id === 2).status, "todo", "null-assignee in_progress task must be released to todo");
    assert.equal(nudges.length, 1);
    assert.equal(supervisor.store.readTaskCase(proj, "催单上限", 1).nudgeCount, 1);

    // Simulate slight board tick (lastMovedMs > lastNudgeAt) like a ticking worker -> sends nudge #2 and persists nudgeCount=2 (NOT 1!)
    const c1 = supervisor.store.readTaskCase(proj, "催单上限", 1);
    supervisor.store.writeTaskCase(proj, "催单上限", 1, { ...c1, lastNudgeAt: Date.now() - 300_000, lastActionAt: Date.now() - 300_000 });
    await store.update((st) => {
      st.tasks[0].updatedAt = new Date(Date.now() - 180_000).toISOString();
    });
    await supervisor.runCycle({ force: true });
    assert.equal(nudges.length, 2);
    assert.equal(supervisor.store.readTaskCase(proj, "催单上限", 1).nudgeCount, 2, "nudgeCount must increment monotonically to 2");

    // Simulate another slight board tick -> MUST hit maxNudgesPerTask (2) cap and NOT spam nudge #3!
    const c2 = supervisor.store.readTaskCase(proj, "催单上限", 1);
    supervisor.store.writeTaskCase(proj, "催单上限", 1, { ...c2, lastNudgeAt: Date.now() - 300_000, lastActionAt: Date.now() - 300_000 });
    await store.update((st) => {
      st.tasks[0].updatedAt = new Date(Date.now() - 180_000).toISOString();
    });
    await supervisor.runCycle({ force: true });
    assert.equal(nudges.length, 2, "must enforce maxNudgesPerTask=2 and never spam 3rd/4th identical nudge");

    // P1-1: callback_recover 45s short cooldown (recovers after 50s without waiting 150s)
    const cbStore = await openBoard("回调快冷却", proj);
    await cbStore.update((st) => {
      st.goal = "Callback 45s cooldown";
      st.project = proj;
      st.agents["回调快冷却-w1"] = { name: "回调快冷却-w1", role: "worker", status: "online", lastSeen: oldIso };
      st.tasks.push({ id: 1, title: "回调任务", status: "in_progress", assignee: "回调快冷却-w1", dependsOn: [], updatedAt: oldIso });
    });
    const cbSent = [];
    const cbSupervisor = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "回调快冷却", project: proj, label: "回调快冷却" }],
      openStoreFn: async () => cbStore,
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({
          ok: true,
          user_interacting: false,
          idle_seconds: 60,
          entries: [{ id: "c-cb", title: "回调快冷却-w1", is_in_progress: false, is_ready: true }],
        }),
        inspectChat: async () => ({
          ok: true,
          is_streaming: false,
          has_composer: true,
          composer_draft_empty: true,
          last_assistant_reply: "由于当前子代理唤醒回调回合未挂载本地命令执行通道，请回复「继续」恢复通道。",
          error_banner: "",
        }),
        sendReply: async (r) => {
          cbSent.push(r.text);
          return { ok: true };
        },
      },
    });
    await cbSupervisor.runCycle({ force: false });
    assert.equal(cbSent.length, 1);
    // 50s later (>= 45s, < 150s taskCooldownSec) -> must recover immediately!
    const cbCase = cbSupervisor.store.readTaskCase(proj, "回调快冷却", 1);
    assert.equal(cbCase.lastActionKind, "callback_recover");
    cbSupervisor.store.writeTaskCase(proj, "回调快冷却", 1, { ...cbCase, lastActionAt: Date.now() - 50_000 });
    await cbSupervisor.runCycle({ force: false });
    assert.equal(cbSent.length, 2, "2nd callback_recover must trigger after 45s short cooldown instead of waiting 150s");

    // P1-11: executeCardAction serializes with runCycle, passes ignoreKeyboardGuard=true, increments handoverCount
    let manualLaunchOpts = null;
    const order = [];
    const cardSupervisor = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "回调快冷却", project: proj, label: "回调快冷却" }],
      openStoreFn: async () => cbStore,
      launchFn: async (opts) => {
        order.push("card_handover");
        manualLaunchOpts = opts;
        return { ok: true, code: "OK", results: [{ name: opts.workers[0].name, submitted: true }] };
      },
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => {
          await new Promise((r) => setTimeout(r, 50));
          order.push("cycle_health_done");
          return { ok: true, authorized: true, launcher_lock_active: false };
        },
        listSidebar: async () => ({ ok: true, user_interacting: false, idle_seconds: 60, entries: [] }),
      },
    });
    const { card } = cardSupervisor.store.upsertCard({
      dedupKey: "manual:test",
      swarm: "回调快冷却",
      project: proj,
      taskId: 1,
      assignee: "回调快冷却-w1",
      title: "手动交接卡",
      summary: "需要手动换窗",
    });
    const pCycle = cardSupervisor.runCycle({ force: false });
    const pCard = cardSupervisor.executeCardAction(card.id, "handover_new_window");
    const [, cardRes] = await Promise.all([pCycle, pCard]);
    assert.equal(cardRes.ok, true);
    assert.deepEqual(order, ["cycle_health_done", "card_handover"], "executeCardAction must serialize after in-flight runCycle");
    assert.equal(manualLaunchOpts?.ignoreKeyboardGuard, true, "manual handover card button must pass ignoreKeyboardGuard=true");
    assert.equal(cardSupervisor.store.readTaskCase(proj, "回调快冷却", 1).handoverCount, 1, "manual handover must increment handoverCount");

    // Map pruning + reloadConfig timer reschedule
    cardSupervisor.stoppedFirstSeen.set("stale-board#99@ghost", Date.now() - 10_000);
    cardSupervisor.missingStreaks.set("stale-board#99@ghost", { count: 2, partialCount: 0, firstAt: Date.now() });
    cardSupervisor._pruneTrackingMaps([], Date.now());
    assert.equal(cardSupervisor.stoppedFirstSeen.size, 0, "stoppedFirstSeen must be pruned when tasks leave in_progress");
    assert.equal(cardSupervisor.missingStreaks.size, 0, "missingStreaks must be pruned when tasks leave in_progress");

    cardSupervisor.start();
    const timerBefore = cardSupervisor.timer;
    saveSupervisorOverride({ pollIntervalMs: 25_000 }, cardSupervisor.supervisorConfigPath);
    cardSupervisor.reloadConfig();
    assert.notEqual(cardSupervisor.timer, timerBefore, "reloadConfig must reschedule active timer when pollIntervalMs changes");
    assert.equal(cardSupervisor.config.pollIntervalMs, 25_000);
    cardSupervisor.stop();
  }

  // -------------------------------------------------------------------------
  // 11. P0-4: swarmctl done duplicate overwrite guard + --force files preservation
  //     + Dashboard 0-Worker "待启动（0 Worker）" badge
  // -------------------------------------------------------------------------
  {
    const { proj } = mkEnv("t11-swarmctl-dash");
    const base = ["--project", proj, "--swarm", "防覆写看板"];
    assert.equal((await ctl(["join", ...base, "--agent", "manager", "--role", "manager", "--goal", "Guard done"])).code, 0);
    assert.equal((await ctl(["create", ...base, "--agent", "manager", "--title", "Task One"])).code, 0);
    assert.equal((await ctl(["claim", ...base, "--agent", "w1"])).code, 0);
    assert.equal((await ctl(["done", ...base, "--agent", "w1", "--task", "1", "--summary", "original delivery"])).code, 0);

    // Seed original files list on task #1 (simulating a completed task where files were recorded at original done)
    const boardJsonPath = path.join(proj, ".swarm", "防覆写看板.json");
    const rawBoard = JSON.parse(fs.readFileSync(boardJsonPath, "utf8"));
    rawBoard.tasks[0].files = ["src/kept_feature.ts", "test/kept_feature.test.ts"];
    fs.writeFileSync(boardJsonPath, JSON.stringify(rawBoard, null, 2), "utf8");

    // Duplicate `swarmctl done` without --force MUST fail with [SWARM_ALREADY_DONE] and NOT mutate task!
    const dup = await ctl(["done", ...base, "--agent", "w2", "--task", "1", "--summary", "accidental overwrite"]);
    assert.equal(dup.code, 1, "duplicate done on already-done task without --force must exit 1");
    assert.match(dup.out, /\[SWARM_ALREADY_DONE\] Task #1 is already done \(by w1\); pass --force to overwrite/);
    const afterDup = JSON.parse(fs.readFileSync(boardJsonPath, "utf8"));
    assert.equal(afterDup.tasks[0].result, "original delivery", "rejected duplicate done must NOT overwrite result");
    assert.deepEqual(afterDup.tasks[0].files, ["src/kept_feature.ts", "test/kept_feature.test.ts"]);

    // With --force: succeeds AND preserves existing t.files when changedFiles() is empty!
    const forced = await ctl(["done", ...base, "--agent", "w2", "--task", "1", "--summary", "verified forced update", "--force"]);
    assert.equal(forced.code, 0, "done --force on already-done task must succeed");
    const afterForce = JSON.parse(fs.readFileSync(boardJsonPath, "utf8"));
    assert.equal(afterForce.tasks[0].result, "verified forced update");
    assert.deepEqual(
      afterForce.tasks[0].files,
      ["src/kept_feature.ts", "test/kept_feature.test.ts"],
      "--force done must preserve existing non-empty t.files when git changedFiles is empty",
    );

    // Dashboard 0-Worker "待启动（0 Worker）" badge on unstarted board
    const unstartedBase = ["--project", proj, "--swarm", "待启动看板"];
    assert.equal((await ctl(["join", ...unstartedBase, "--agent", "manager", "--role", "manager", "--goal", "Unstarted"])).code, 0);
    assert.equal((await ctl(["create", ...unstartedBase, "--agent", "manager", "--title", "First wave task"])).code, 0);

    const { server } = await createDashboardServer({
      enableWatcher: false,
      enableSupervisor: false,
      supervisorOptions: {
        homeDir: path.join(tmpRoot, "t11-dash-home"),
        axConfigPath: path.join(tmpRoot, "no-ax.json"),
      },
    });
    await new Promise((r) => server.listen(0, "127.0.0.1", r));
    try {
      const port = server.address().port;
      const boardsList = await (await fetch(`http://127.0.0.1:${port}/api/boards`)).json();
      const unstartedBoard = boardsList.find((b) => b.swarm === "待启动看板");
      assert.ok(unstartedBoard, "unstarted board must appear in /api/boards");
      assert.equal(unstartedBoard.unstarted, true);
      assert.match(unstartedBoard.label, /待启动（0 Worker）/);
      const html = await (await fetch(`http://127.0.0.1:${port}/`)).text();
      assert.match(html, /unstarted_board:\s*"待启动（0 Worker）"/);
    } finally {
      server.close();
    }
  }

  // -------------------------------------------------------------------------
  // 12. Anti-avalanche wave_relay guards: flagged permission wait freeze,
  //     unclaimed boot cap (=2) across >95s windows, and unmerged worktree check on shared board
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t12-anti-avalanche");
    const { execFileSync } = await import("node:child_process");
    execFileSync("git", ["-C", proj, "init", "-q"]);
    execFileSync("git", ["-C", proj, "config", "user.name", "Test"]);
    execFileSync("git", ["-C", proj, "config", "user.email", "test@example.com"]);
    fs.writeFileSync(path.join(proj, "README.md"), "init\n");
    execFileSync("git", ["-C", proj, "add", "-A"]);
    execFileSync("git", ["-C", proj, "commit", "-qm", "init"]);

    const store = await openBoard("防雪崩验证", proj);
    const nowIso = new Date().toISOString();
    await store.update((st) => {
      st.goal = "Prevent runaway window launches";
      st.project = proj;
      st.isolationMode = "shared";
      st.agents["防雪崩验证-w1"] = { name: "防雪崩验证-w1", role: "worker", status: "online", lastSeen: nowIso };
      st.tasks.push(
        { id: 1, title: "已做完但未合入", status: "done", assignee: "防雪崩验证-w1", dependsOn: [], worktree: { status: "active", branch: "swarm/t1", path: path.join(proj, ".swarm", "worktrees", "t1") }, updatedAt: nowIso },
        { id: 2, title: "独立可领1", status: "todo", assignee: null, dependsOn: [], updatedAt: nowIso },
        { id: 3, title: "独立可领2", status: "todo", assignee: null, dependsOn: [], updatedAt: nowIso },
        { id: 4, title: "独立可领3", status: "todo", assignee: null, dependsOn: [], updatedAt: nowIso },
        { id: 5, title: "独立可领4", status: "todo", assignee: null, dependsOn: [], updatedAt: nowIso },
        { id: 6, title: "依赖未合入#1的下游", status: "todo", assignee: null, dependsOn: [1], updatedAt: nowIso },
      );
    });

    const spawned = [];
    let mockSidebar = [
      { id: "c_w2", title: "防雪崩验证-w2", is_in_progress: false, is_flagged: true },
    ];
    const supervisor = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "no-ax.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "防雪崩验证", project: proj, label: "防雪崩验证" }],
      openStoreFn: async () => store,
      launchFn: async (opts) => {
        spawned.push(...opts.workers.map((w) => w.name));
        return { ok: true, code: "OK", results: opts.workers.map((w) => ({ name: w.name, status: "launched", conversationId: `c_${w.name}` })) };
      },
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({ ok: true, user_interacting: false, idle_seconds: 120, entries: mockSidebar }),
      },
    });

    const ops0 = supervisor.store.readBoardOps(proj, "防雪崩验证");
    ops0.conversationIdByAgent = { "防雪崩验证-w2": "c_w2", "防雪崩验证-w3": "c_w3" };
    ops0.pendingLaunches = [
      { name: "防雪崩验证-w2", at: Date.now() - 360_000, conversationId: "c_w2", role: "worker" }, // 6m ago, flagged on folder permission
      { name: "防雪崩验证-w3", at: Date.now() - 300_000, conversationId: "c_w3", role: "worker" }, // 5m ago, still streaming
    ];
    supervisor.store.writeBoardOps(proj, "防雪崩验证", ops0);

    // Cycle 1: w2 is flagged (e.g. folder permission prompt) + #1 unmerged worktree blocks #6 even in shared mode
    await supervisor.runCycle({ force: true });
    assert.equal(spawned.length, 0, "MUST NOT spawn extra windows when a newly launched window is waiting on flagged approval");
    const cards1 = supervisor.store.readCards();
    assert.ok(cards1.some((c) => String(c.dedupKey).startsWith("approval_wait:")), "must surface approval_wait card");
    assert.ok(cards1.some((c) => String(c.dedupKey).startsWith("upstream_unmerged:")), "must surface upstream_unmerged card even on shared board when ancestor has unmerged worktree");

    // Cycle 2: User grants permission -> w2 & w3 both streaming (still unclaimed after 5-6m) -> unclaimed boot cap (=2) freezes 3rd window!
    mockSidebar = [
      { id: "c_w2", title: "防雪崩验证-w2", is_in_progress: true, is_flagged: false },
      { id: "c_w3", title: "防雪崩验证-w3", is_in_progress: true, is_flagged: false },
    ];
    await supervisor.runCycle({ force: true });
    assert.equal(spawned.length, 0, "MUST NOT spawn 3rd+ window while 2 unclaimed booting workers are still streaming past 95s");
    assert.equal(supervisor.store.readCards().some((c) => String(c.dedupKey).startsWith("approval_wait:")), false, "approval_wait card must auto-dismiss once flag clears");

    // Cycle 3: w2 stopped cleanly (not flagged, not streaming) -> only 1 streaming unclaimed (w3) < cap 2 -> spawns exactly 1 replacement!
    mockSidebar = [
      { id: "c_w2", title: "防雪崩验证-w2", is_in_progress: false, is_flagged: false },
      { id: "c_w3", title: "防雪崩验证-w3", is_in_progress: true, is_flagged: false },
    ];
    await supervisor.runCycle({ force: true });
    assert.equal(spawned.length, 1, "should spawn 1 replacement once dead launch clears and unclaimed count drops below cap");
  }

  // 14. Anti-premature-handover guards: active workspace mtime, mid-task silence < staleSilenceMinutes, and window_title_mismatch
  {
    const home = path.join(tmpRoot, "home-anti-steal");
    const proj = path.join(tmpRoot, "proj-anti-steal");
    const wtDir = path.join(proj, ".swarm", "worktrees", "t1");
    fs.mkdirSync(wtDir, { recursive: true });
    fs.writeFileSync(path.join(wtDir, "active_work.py"), "print('running')\n");
    const store = await openBoard("防抢单保护", proj);
    const min15Ago = new Date(Date.now() - 15 * 60_000).toISOString();
    await store.update((st) => {
      st.goal = "防抢单测试";
      st.project = proj;
      st.agents["防抢单保护-w1"] = { name: "防抢单保护-w1", role: "worker", client: "swarmctl", status: "online", lastSeen: min15Ago };
      st.agents["防抢单保护-w2"] = { name: "防抢单保护-w2", role: "worker", client: "swarmctl", status: "online", lastSeen: min15Ago };
      st.agents["防抢单保护-w3"] = { name: "防抢单保护-w3", role: "worker", client: "swarmctl", status: "online", lastSeen: min15Ago };
      st.tasks.push(
        {
          id: 1,
          title: "活跃工作树长任务",
          status: "in_progress",
          assignee: "防抢单保护-w1",
          dependsOn: [],
          claimedAt: min15Ago,
          updatedAt: min15Ago,
          progressAt: min15Ago,
          worktree: { path: wtDir, branch: "swarm/anti/t1", status: "active" },
        },
        {
          id: 2,
          title: "标题错配长任务",
          status: "in_progress",
          assignee: "防抢单保护-w2",
          dependsOn: [],
          claimedAt: min15Ago,
          updatedAt: min15Ago,
          progressAt: min15Ago,
        },
        {
          id: 3,
          title: "中途静默未收尾任务",
          status: "in_progress",
          assignee: "防抢单保护-w3",
          dependsOn: [],
          claimedAt: min15Ago,
          updatedAt: min15Ago,
          progressAt: min15Ago,
        },
      );
    });

    const handovers = [];
    const sup = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "no-ax.json"),
      supervisorConfigPath: path.join(home, "no-sup.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "防抢单保护", project: proj, label: "防抢单保护" }],
      openStoreFn: async () => store,
      launchFn: async (opts) => {
        handovers.push(opts);
        return { ok: true, code: "OK", results: opts.workers.map((w) => ({ name: w.name, status: "launched" })) };
      },
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({
          ok: true,
          user_interacting: false,
          idle_seconds: 120,
          entries: [
            { id: "c_w1", title: "防抢单保护-w1", is_in_progress: false, is_flagged: false, is_ready: true },
            { id: "c_w2", title: "防抢单保护-w2", is_in_progress: false, is_flagged: false, is_ready: true },
            { id: "c_w3", title: "防抢单保护-w3", is_in_progress: false, is_flagged: false, is_ready: true },
          ],
        }),
        inspectChat: async ({ conversationId }) => {
          if (conversationId === "c_w2") {
            return { ok: false, error: "window_title_mismatch" };
          }
          return {
            ok: true,
            is_streaming: false,
            has_composer: true,
            composer_draft_empty: true,
            last_assistant_reply: "正在执行中等时长步骤，尚未进入收尾阶段。",
            error_banner: "",
          };
        },
        sendReply: async () => ({ ok: true, sent: true }),
      },
    });
    sup.config.staleSilenceMinutes = 25;
    sup.config.maxNudgesPerTask = 2;
    sup.config.taskCooldownSec = 30;

    sup.store.writeTaskCase(proj, "防抢单保护", 1, {
      taskId: 1, swarm: "防抢单保护", project: proj, assignee: "防抢单保护-w1",
      status: "in_progress", nudgeCount: 1, lastNudgeAt: Date.now() - 200_000, lastActionAt: Date.now() - 200_000,
    });
    sup.store.writeTaskCase(proj, "防抢单保护", 2, {
      taskId: 2, swarm: "防抢单保护", project: proj, assignee: "防抢单保护-w2",
      status: "in_progress", inspectFailCount: 1, lastActionAt: Date.now() - 200_000,
    });
    sup.store.writeTaskCase(proj, "防抢单保护", 3, {
      taskId: 3, swarm: "防抢单保护", project: proj, assignee: "防抢单保护-w3",
      status: "in_progress", nudgeCount: 1, lastNudgeAt: Date.now() - 200_000, lastActionAt: Date.now() - 200_000,
    });

    await sup.runCycle({ force: false });
    assert.equal(handovers.length, 0, "MUST NOT handover #1 (active worktree mtime), #2 (window_title_mismatch < staleSilenceMinutes), or #3 (ambiguous mid-task idle < staleSilenceMinutes)");
    const c1 = sup.store.readTaskCase(proj, "防抢单保护", 1);
    assert.equal(c1.handoverCount || 0, 0);
    assert.equal(c1.lastActionKind, "defer_wait", "#1 active worktree must defer cleanly");
    const c3 = sup.store.readTaskCase(proj, "防抢单保护", 3);
    assert.equal(c3.nudgeCount, 2, "#3 must send 2nd nudge instead of hijacking mid-task");
  }

  // 15. Multi-Gemini unbound board pooling + active worktree subprocess protection (e.g. read-only codex-run in t5)
  {
    const home = path.join(tmpRoot, "home-multi-proc");
    const proj = path.join(tmpRoot, "proj-multi-proc");
    const wtDir = path.join(proj, ".swarm", "worktrees", "t5");
    fs.mkdirSync(wtDir, { recursive: true });
    const oldFile = path.join(wtDir, "stale_edit.py");
    fs.writeFileSync(oldFile, "x = 1\n");
    const min30AgoMs = Date.now() - 30 * 60_000;
    fs.utimesSync(oldFile, min30AgoMs / 1000, min30AgoMs / 1000);
    const min30AgoIso = new Date(min30AgoMs).toISOString();

    const store = await openBoard("多实例护航", proj);
    await store.update((st) => {
      st.goal = "多实例+只读子进程保护";
      st.project = proj;
      st.agents["多实例护航-w2"] = { name: "多实例护航-w2", role: "worker", client: "swarmctl", status: "online", lastSeen: min30AgoIso };
      st.agents["多实例护航-w5"] = { name: "多实例护航-w5", role: "worker", client: "swarmctl", status: "online", lastSeen: min30AgoIso };
      st.tasks.push(
        {
          id: 2,
          title: "后台Gemini实例活跃任务",
          status: "in_progress",
          assignee: "多实例护航-w2",
          dependsOn: [],
          claimedAt: min30AgoIso,
          updatedAt: min30AgoIso,
          progressAt: min30AgoIso,
        },
        {
          id: 5,
          title: "只读Codex审查进行中任务",
          status: "in_progress",
          assignee: "多实例护航-w5",
          dependsOn: [],
          claimedAt: min30AgoIso,
          updatedAt: min30AgoIso,
          progressAt: min30AgoIso,
          worktree: { path: wtDir, branch: "swarm/multi/t5", status: "active" },
        },
      );
    });

    const inspectPids = [];
    const launched = [];
    const multiSup = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "no-ax.json"),
      supervisorConfigPath: path.join(home, "no-sup.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "多实例护航", project: proj, label: "多实例护航" }],
      openStoreFn: async () => store,
      launchFn: async (opts) => {
        launched.push(opts);
        return { ok: true, code: "OK", results: opts.workers.map((w) => ({ name: w.name, status: "launched" })) };
      },
      listWorktreeProcessesFn: () => `38370 /opt/homebrew/bin/codex-run -C ${wtDir} -e xhigh -t 900`,
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({
          ok: true,
          authorized: true,
          launcher_lock_active: false,
          attached_instances: [
            { pid: 96620, bundle_id: "com.custom.gemini.second", bundle_path: "/Applications/Gemini-2.app", app_name: "Gemini-2.app", frontmost: true },
            { pid: 93363, bundle_id: "com.google.GeminiMacOS", bundle_path: "/Applications/Gemini.app", app_name: "Gemini.app", frontmost: false },
          ],
        }),
        listSidebar: async ({ targetPid = null } = {}) => {
          if (targetPid === 93363) {
            return {
              ok: true,
              gemini_pid: 93363,
              user_interacting: false,
              idle_seconds: 120,
              entries: [
                { id: "c_bg_w2", title: "多实例护航-w2", is_in_progress: true, is_flagged: false, is_ready: false },
              ],
            };
          }
          // Default / frontmost PID 96620 has unrelated chats only (neither w2 nor w5)
          return {
            ok: true,
            gemini_pid: 96620,
            user_interacting: false,
            idle_seconds: 120,
            entries: [{ id: "c_other", title: "PainRadar", is_in_progress: false, is_flagged: false }],
          };
        },
        inspectChat: async ({ targetPid }) => {
          inspectPids.push(targetPid);
          return { ok: true, is_streaming: false, has_composer: true, composer_draft_empty: true, last_assistant_reply: "" };
        },
      },
    });

    const opsMulti = multiSup.store.readBoardOps(proj, "多实例护航");
    opsMulti.conversationIdByAgent = { "多实例护航-w2": "c_bg_w2", "多实例护航-w5": "c_missing_w5" };
    multiSup.store.writeBoardOps(proj, "多实例护航", opsMulti);

    // Run 3 cycles so #5 crosses missingStreaks >= 3 threshold and hits Case A2 deep-scroll + active process check
    for (let i = 0; i < 3; i++) {
      await multiSup.runCycle({ force: false });
    }

    assert.equal(launched.length, 0, "MUST NOT handover #2 (streaming in background Gemini PID 93363) or #5 (active codex-run subprocess in wtDir)");
    assert.equal(multiSup.store.readTaskCase(proj, "多实例护航", 2), null, "#2 found streaming in background Gemini PID 93363 must NOT become missing_sidebar");
    const c5 = multiSup.store.readTaskCase(proj, "多实例护航", 5);
    assert.equal(c5.lastActionKind, "defer_wait", "#5 with active codex-run process on worktree MUST defer cleanly");
    assert.ok(c5.lastWorkActivityAt > min30AgoMs, "must record lastWorkActivityAt when active process detected");
    assert.equal(c5.handoverCount || 0, 0);
  }

  // -------------------------------------------------------------------------
  // 13. Automated POLICY_DECISION_DENY handoff closed loop:
  //     (a) recovery.js extracts <<<SWARM_HANDOFF>>> & passes real --session to fresh window;
  //     (b) entry.is_error bypasses 120s heartbeat guard;
  //     (c) first-time policy deny under full slots releases task & emits handover_queued (NOT false repeat-poison);
  //     (d) wave_relay.js prioritizes checkpoint handover #5 over untouched #2, injects focus & rolls back on USER_KEYBOARD_ACTIVE;
  //     (e) swarmctl done --status todo stores task.handover & claim prioritizes handover; launch_cli --task works!
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t13-policy-handoff-e2e");
    const store = await openBoard("策略自动交接", proj);
    const nowIso = new Date().toISOString();
    const min10AgoIso = new Date(Date.now() - 10 * 60_000).toISOString();
    await store.update((st) => {
      st.goal = "Automated policy deny handover";
      st.project = proj;
      st.agents["策略自动交接-w1"] = { name: "策略自动交接-w1", role: "worker", status: "online", lastSeen: nowIso };
      st.tasks.push(
        { id: 1, title: "Untouched lower-id task", status: "todo", assignee: null, dependsOn: [], updatedAt: min10AgoIso, notes: [] },
        {
          id: 5,
          title: "T05 verify",
          status: "in_progress",
          assignee: "策略自动交接-w1",
          dependsOn: [],
          updatedAt: nowIso, // < 120s ago! Must still be inspected immediately because entry.is_error === true
          progressAt: nowIso,
          notes: [],
        },
      );
      st.locks["src/arch_fitness.rs"] = { by: "策略自动交接-w1", taskId: 5, at: nowIso };
    });

    const launchedSpecs = [];
    const supA = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "策略自动交接", project: proj, label: "策略自动交接" }],
      openStoreFn: async () => store,
      launchFn: async (opts) => {
        launchedSpecs.push(opts);
        return { ok: true, code: "OK", results: [{ name: opts.workers[0].name, submitted: true, conversationId: "c_fresh_w2" }] };
      },
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({
          ok: true,
          user_interacting: false,
          idle_seconds: 60,
          entries: [
            { id: "c_w1", title: "策略自动交接-w1", is_in_progress: false, is_flagged: false, is_ready: true, is_error: true },
          ],
        }),
        inspectChat: async () => ({
          ok: true,
          is_streaming: false,
          has_composer: true,
          composer_draft_empty: true,
          error_banner: "",
          last_assistant_reply: [
            "发起第 2 轮 codex-run 复审触发 POLICY_DECISION_DENY 策略误拦，连 swarmctl 也被拒绝，已停回合。",
            "<<<SWARM_HANDOFF>>>",
            "task: #5",
            "worktree: /Volumes/SSD/Projects/Kortex/.swarm/worktrees/t5",
            "review_session: 01a2a730-6c43-7173-b21f-91d4c5ded53e",
            "completed: 7 条 Major 全部修复且 67/67 通过",
            "next: 携带 --session 01a2a730-6c43-7173-b21f-91d4c5ded53e 跑第 2 轮只读复审拿 PASS 结单",
            "<<<END_SWARM_HANDOFF>>>",
          ].join("\n"),
        }),
      },
    });
    const opsA = supA.store.readBoardOps(proj, "策略自动交接");
    opsA.conversationIdByAgent = { "策略自动交接-w1": "c_w1" };
    supA.store.writeBoardOps(proj, "策略自动交接", opsA);

    await supA.runCycle({ force: false });
    assert.equal(launchedSpecs.length, 1, "entry.is_error=true poisoned worker MUST bypass 120s guard and auto-handover immediately");
    assert.equal(launchedSpecs[0].workers[0].taskId, 5);
    assert.match(launchedSpecs[0].workers[0].focus, /01a2a730-6c43-7173-b21f-91d4c5ded53e/, "fresh handover window MUST receive extracted --session ID");
    assert.match(launchedSpecs[0].workers[0].focus, /\/\.swarm\/worktrees\/t5/);
    const afterA = await store.view();
    assert.equal(afterA.locks["src/arch_fitness.rs"], undefined, "poisoned worker lock must be released");
    const t5AfterA = afterA.tasks.find((t) => t.id === 5);
    assert.equal(t5AfterA.status, "todo");
    assert.equal(t5AfterA.assignee, launchedSpecs[0].workers[0].name, "task #5 must be reserved for fresh handover worker");
    assert.ok(t5AfterA.handover?.summary?.includes("01a2a730-6c43-7173-b21f-91d4c5ded53e"), "task.handover must persist extracted summary");

    // (c) + (d): First-time POLICY_DECISION_DENY when slots exceed maxGlobal -> releases task & emits handover_queued card;
    // then wave_relay prioritizes handover #5 over untouched #1, rolls back on USER_KEYBOARD_ACTIVE, and launches with focus once idle!
    const { home: homeB, proj: projB } = mkEnv("t13-wave-handover");
    const storeB = await openBoard("波次交接", projB);
    await storeB.update((st) => {
      st.goal = "Wave handover priority";
      st.project = projB;
      st.agents["波次交接-w1"] = { name: "波次交接-w1", role: "worker", status: "offline", lastSeen: min10AgoIso };
      st.agents["波次交接-w2"] = { name: "波次交接-w2", role: "worker", status: "online", lastSeen: nowIso };
      st.tasks.push(
        { id: 1, title: "Untouched fresh task", status: "todo", assignee: null, dependsOn: [], updatedAt: min10AgoIso, notes: [] },
        { id: 2, title: "Busy peer task", status: "in_progress", assignee: "波次交接-w2", dependsOn: [], updatedAt: nowIso, progressAt: nowIso, notes: [] },
        {
          id: 5,
          title: "T05 checkpoint handover",
          status: "todo",
          assignee: null,
          dependsOn: [],
          updatedAt: nowIso,
          worktree: { path: "/tmp/wt/t5", branch: "swarm/demo/t5", status: "handover", lastCheckpointSha: "abc12345" },
          handover: {
            from: "波次交接-w1",
            at: nowIso,
            summary: "【检查点接力】剩余：带 --session 99887766-aaaa-bbbb 跑第 2 轮复审拿 PASS 结单。",
            worktreePath: "/tmp/wt/t5",
            commitSha: "abc12345",
          },
          notes: [{ by: "波次交接-w1", at: nowIso, text: "【检查点接力】剩余：带 --session 99887766-aaaa-bbbb 跑第 2 轮复审拿 PASS 结单。" }],
        },
      );
    });
    // Force maxPerBoardWorkers=1 so #5 hits board_concurrency_cap first -> emits handover_queued card with copyPrompt!
    saveSupervisorOverride({ maxPerBoardWorkers: 1, maxGlobalWorkers: 6 }, path.join(homeB, "supervisor-config.json"));
    const waveLaunches = [];
    let failKbOnce = true;
    const supB = new SwarmSupervisor({
      homeDir: homeB,
      axConfigPath: path.join(homeB, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "波次交接", project: projB, label: "波次交接" }],
      openStoreFn: async () => storeB,
      launchFn: async (opts) => {
        waveLaunches.push(opts);
        if (failKbOnce) {
          failKbOnce = false;
          return { ok: false, code: "USER_KEYBOARD_ACTIVE", results: [] };
        }
        return { ok: true, code: "OK", results: [{ name: opts.workers[0].name, submitted: true, conversationId: "c_w3" }] };
      },
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({
          ok: true,
          user_interacting: false,
          idle_seconds: 60,
          entries: [{ id: "c_w2", title: "波次交接-w2", is_in_progress: true, is_flagged: false, is_ready: false }],
        }),
        inspectChat: async () => ({ ok: true, is_streaming: true }),
      },
    });
    await supB.runCycle({ force: false });
    assert.equal(waveLaunches.length, 0, "board_concurrency_cap=1 must hold auto-spawn");
    const queuedCards = supB.store.readCards().filter((c) => String(c.dedupKey || "").startsWith("handover_queued:"));
    assert.equal(queuedCards.length, 1, "slot-capped checkpoint handover MUST emit handover_queued card");
    assert.ok(queuedCards[0].copyPrompt?.includes("99887766-aaaa-bbbb"), "queued card must include ready-to-copy prompt with --session");
    assert.ok(queuedCards[0].copyPrompt?.includes("--task 5"), "queued card prompt must pin --task 5");

    // Raise cap to 4: first attempt hits USER_KEYBOARD_ACTIVE -> rolls back #5 reservation to assignee=null!
    saveSupervisorOverride({ maxPerBoardWorkers: 4, maxGlobalWorkers: 6 }, path.join(homeB, "supervisor-config.json"));
    supB.reloadConfig();
    await supB.runCycle({ force: false });
    assert.equal(waveLaunches.length, 1);
    assert.equal(waveLaunches[0].workers[0].taskId, 5, "wave_relay MUST prioritize checkpoint handover #5 over untouched #1");
    assert.match(waveLaunches[0].workers[0].focus, /99887766-aaaa-bbbb/);
    const afterKb = await storeB.view();
    assert.equal(afterKb.tasks.find((t) => t.id === 5).assignee, null, "USER_KEYBOARD_ACTIVE MUST roll back handover reservation cleanly");

    // Next cycle succeeds -> reserves #5 and clears handover_queued card!
    await supB.runCycle({ force: false });
    assert.equal(waveLaunches.length, 2);
    assert.equal(waveLaunches[1].workers[0].taskId, 5);
    assert.equal(
      supB.store.readCards().some((c) => String(c.dedupKey || "").startsWith("handover_queued:")),
      false,
      "successful handover wave_relay MUST clear handover_queued card",
    );

    // (e) swarmctl done --status todo + claim priority + launch_cli --task parsing & dry-run
    const { proj: projC } = mkEnv("t13-swarmctl-handover");
    const runCtl = (args) => ctl(args, "");
    const baseC = ["--project", projC, "--swarm", "交接顺序"];
    assert.equal((await runCtl(["join", ...baseC, "--agent", "manager", "--role", "manager", "--isolation", "shared"])).code, 0);
    assert.equal((await runCtl(["create", ...baseC, "--agent", "manager", "--title", "Fresh task #1"])).code, 0);
    assert.equal((await runCtl(["create", ...baseC, "--agent", "manager", "--title", "Handover task #2"])).code, 0);
    assert.equal((await runCtl(["claim", ...baseC, "--agent", "w1", "--task", "2"])).code, 0);
    const longHandoff = "【检查点接力】" + "完成大量修复。".repeat(85) + "剩余：携带 --session 11223344-5566-7788 跑第 2 轮复审拿 PASS 结单。";
    const doneTodo = await runCtl(["done", ...baseC, "--agent", "w1", "--task", "2", "--status", "todo", "--summary", longHandoff]);
    assert.equal(doneTodo.code, 0);
    // Next fresh worker claiming without --task MUST receive handover #2 AHEAD of untouched #1 AND see full --session!
    const claimNext = await runCtl(["claim", ...baseC, "--agent", "w2"]);
    assert.equal(claimNext.code, 0);
    assert.match(claimNext.out, /TASK #2\b/, "swarmctl claim MUST prioritize checkpoint handover #2 ahead of untouched #1");
    assert.match(claimNext.out, /CHECKPOINT HANDOVER/, "claim output must highlight CHECKPOINT HANDOVER banner");
    assert.match(claimNext.out, /11223344-5566-7788/, "long handoff summary & broadcast must preserve trailing --session past 500 chars");

    const parsedCli = parseLaunchCliArgs(["1", projC, "--swarm", "交接顺序", "--task", "2", "--release-handover", "--dry-run"]);
    assert.equal(parsedCli.taskId, 2);
    assert.equal(parsedCli.releaseHandover, true);
    const cliLogs = [];
    const cliRc = await runLaunchCli(["1", projC, "--swarm", "交接顺序", "--task", "2", "--dry-run"], {
      log: (s) => cliLogs.push(s),
      errLog: (s) => cliLogs.push(s),
    });
    assert.equal(cliRc, 0);
    assert.match(cliLogs.join("\n"), /--task 2/);
    assert.match(cliLogs.join("\n"), /11223344-5566-7788/);

    // Dashboard /api exposes isHandover + handoffPrompt for checkpoint todo task
    assert.equal((await runCtl(["done", ...baseC, "--agent", "w2", "--task", "2", "--status", "todo", "--summary", "【检查点接力】带 --session aabbccdd-eeff 复审"])).code, 0);
    const srvC = await createDashboardServer({ port: 0, enableWatcher: false, enableSupervisor: false });
    try {
      await new Promise((r) => srvC.server.listen(0, "127.0.0.1", r));
      const port = srvC.server.address().port;
      const apiJson = await (await fetch(`http://127.0.0.1:${port}/api?swarm=${encodeURIComponent("交接顺序")}&project=${encodeURIComponent(projC)}`)).json();
      const apiT2 = apiJson.tasks.find((t) => t.id === 2);
      assert.equal(apiT2.isHandover, true);
      assert.ok(apiT2.handoffPrompt?.includes("--task 2"), "Dashboard /api must expose copyable handoffPrompt pinning --task 2");
      assert.ok(apiT2.handoffPrompt?.includes("aabbccdd-eeff"), "Dashboard /api handoffPrompt must include extracted --session");
    } finally {
      await new Promise((r) => srvC.server.close(r));
    }
  }

  // -------------------------------------------------------------------------
  // 14. Anti-sidebar-scroll-loop guards:
  //     (a) Active worktree process skips Case A2 deep-scroll & inspectChat completely (0 UI touches);
  //     (b) Off-screen streaming worker triggers Case A2 at most ONCE per 5m cooldown (no 45s infinite scroll loop!).
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t14-no-scroll-loop");
    const wtDir = path.join(proj, ".swarm", "worktrees", "t5");
    fs.mkdirSync(wtDir, { recursive: true });
    const store = await openBoard("防乱滚验证", proj);
    const min10AgoIso = new Date(Date.now() - 10 * 60_000).toISOString();
    await store.update((st) => {
      st.goal = "Prevent repeated offscreen sidebar deep scrolls";
      st.project = proj;
      st.agents["防乱滚验证-w1"] = { name: "防乱滚验证-w1", role: "worker", status: "online", lastSeen: min10AgoIso };
      st.agents["防乱滚验证-w2"] = { name: "防乱滚验证-w2", role: "worker", status: "online", lastSeen: min10AgoIso };
      st.tasks.push(
        {
          id: 1,
          title: "Offscreen active worktree task",
          status: "in_progress",
          assignee: "防乱滚验证-w1",
          dependsOn: [],
          updatedAt: min10AgoIso,
          progressAt: min10AgoIso,
          worktree: { path: wtDir, branch: "swarm/demo/t5", status: "active" },
          notes: [],
        },
        {
          id: 2,
          title: "Offscreen streaming task without worktree",
          status: "in_progress",
          assignee: "防乱滚验证-w2",
          dependsOn: [],
          updatedAt: min10AgoIso,
          progressAt: min10AgoIso,
          notes: [],
        },
      );
    });

    let deepScrollCalls = 0;
    let inspectCalls = 0;
    const sup = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: "防乱滚验证", project: proj, label: "防乱滚验证" }],
      openStoreFn: async () => store,
      listWorktreeProcessesFn: () => `42424 /opt/homebrew/bin/codex-run --cwd ${wtDir}\n`,
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async ({ allowScroll = false } = {}) => {
          if (allowScroll) {
            deepScrollCalls++;
            return {
              ok: true,
              user_interacting: false,
              idle_seconds: 60,
              entries: [
                { id: "c_offscreen_w2", title: "防乱滚验证-w2", is_in_progress: true, is_flagged: false, is_ready: false },
              ],
            };
          }
          return {
            ok: true,
            sidebar_partial: true,
            user_interacting: false,
            idle_seconds: 60,
            entries: [{ id: "c_other", title: "Top visible chat", is_in_progress: false, is_flagged: false, is_ready: false }],
          };
        },
        inspectChat: async () => {
          inspectCalls++;
          return { ok: true, is_streaming: false, has_composer: true, composer_draft_empty: true, last_assistant_reply: "" };
        },
      },
    });
    const ops = sup.store.readBoardOps(proj, "防乱滚验证");
    ops.conversationIdByAgent = { "防乱滚验证-w1": "c_offscreen_w1", "防乱滚验证-w2": "c_offscreen_w2" };
    sup.store.writeBoardOps(proj, "防乱滚验证", ops);

    // Run 7 cycles (would have triggered deepScrollCalls = 2+ before cooldown fix!)
    for (let i = 0; i < 7; i++) {
      await sup.runCycle({ force: false });
    }
    assert.equal(inspectCalls, 0, "active worktree #1 and streaming offscreen #2 must incur ZERO inspectChat calls");
    assert.equal(deepScrollCalls, 1, "offscreen streaming #2 must deep-check AT MOST ONCE per 5m cooldown (active worktree #1 triggers 0)");
  }

  // -------------------------------------------------------------------------
  // 16. T19 Regression: Stale conversationIdByAgent after blocked->reopen->reclaim
  //     MUST be unbound & retired so Supervisor NEVER nudges old zombie window!
  //     Also freshly claimed tasks (<5m, no final report) MUST NOT get premature nudge_done.
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t16-stale-zombie-nudge");
    const swName = "防僵尸错戳";
    const store = await openBoard(swName, proj);
    const nowMs = Date.now();
    const tBlocked = new Date(nowMs - 25 * 60_000).toISOString();
    const tReopened = new Date(nowMs - 3 * 60_000 - 1000).toISOString();
    const tClaimed = new Date(nowMs - 3 * 60_000).toISOString(); // 3m ago (>120s heartbeat, <5m grace)

    await store.update((st) => {
      st.goal = "Prevent nudging stale pre-reopen conversation";
      st.project = proj;
      st.agents["防僵尸错戳-w2"] = { name: "防僵尸错戳-w2", role: "worker", status: "online", lastSeen: tClaimed };
      st.tasks.push({
        id: 19,
        title: "T19 Reclaimed Task",
        status: "in_progress",
        assignee: "防僵尸错戳-w2",
        dependsOn: [],
        claimedAt: tClaimed,
        progressAt: tClaimed,
        updatedAt: tClaimed,
        reopenedAt: tReopened,
        claimEpoch: 2,
        claimToken: "deadbeef",
        claimHistory: [
          { by: "防僵尸错戳-w2", from: "in_progress", to: "blocked", epoch: 1, at: tBlocked },
          { by: "防僵尸错戳-w2", from: "blocked", to: "todo", epoch: 1, at: tReopened },
        ],
        notes: [],
      });
      st.events.push({ id: 1, at: tBlocked, by: "防僵尸错戳-w2", type: "task_blocked", text: "防僵尸错戳-w2 marked #19 blocked" });
    });

    const sentReplies = [];
    const sup = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: swName, project: proj, label: swName }],
      openStoreFn: async () => store,
      launchFn: async () => ({ ok: false, code: "MOCK_NO_LAUNCH", results: [] }),
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({
          ok: true,
          user_interacting: false,
          idle_seconds: 60,
          entries: [
            { id: "c_old_zombie_w2", title: "Demo项目开发任务处理", is_in_progress: false, is_ready: true, is_flagged: false },
          ],
        }),
        inspectChat: async () => ({
          ok: true,
          is_streaming: false,
          has_composer: true,
          composer_draft_empty: true,
          last_assistant_reply: "旧会话空闲停流",
          error_banner: "",
        }),
        sendReply: async (r) => {
          sentReplies.push(r);
          return { ok: true };
        },
      },
    });
    const ops = sup.store.readBoardOps(proj, swName);
    ops.conversationIdByAgent = { "防僵尸错戳-w2": "c_old_zombie_w2" };
    ops.conversationBoundAtByAgent = { "防僵尸错戳-w2": nowMs - 120 * 60_000 };
    sup.store.writeBoardOps(proj, swName, ops);

    await sup.runCycle({ force: false });
    assert.equal(sentReplies.length, 0, "Supervisor MUST NOT nudge stale pre-reopen conversation c_old_zombie_w2");
    const opsAfter = sup.store.readBoardOps(proj, swName);
    assert.equal(opsAfter.conversationIdByAgent["防僵尸错戳-w2"], undefined, "stale conversationIdByAgent binding must be cleared");
    assert.ok(
      (opsAfter.retiredConversationsByTask["19"] || []).includes("c_old_zombie_w2"),
      "old zombie conversation must be recorded in retiredConversationsByTask['19']",
    );

    // Part B: Even when a fresh conversation IS validly bound after reclaim (3m ago, no final report),
    // Supervisor MUST defer during the 5m startup grace instead of firing premature nudge_done!
    opsAfter.conversationIdByAgent["防僵尸错戳-w2"] = "c_fresh_w2";
    opsAfter.conversationBoundAtByAgent["防僵尸错戳-w2"] = nowMs - 3 * 60_000;
    sup.store.writeBoardOps(proj, swName, opsAfter);
    sup.bridge.listSidebar = async () => ({
      ok: true,
      user_interacting: false,
      idle_seconds: 60,
      entries: [{ id: "c_fresh_w2", title: "Demo Task 19 修复", is_in_progress: false, is_ready: true, is_flagged: false }],
    });
    sup.decideInterruptedTask = async () => ({ action: "mark_done_and_clear", reason: "空闲无信号", source: "rules" });
    await sup.runCycle({ force: false });
    assert.equal(sentReplies.length, 0, "freshly claimed task (<5m, no final report) must defer instead of premature nudge_done");

    // Part C (Anti-false-positive regression!):
    // When ANOTHER agent (w2) previously handed off #20 to todo, and w1 claims #20 —
    // BOTH with legacy missing conversationBoundAtByAgent (boundAt=0) AND when w1 is an existing
    // multi-task window launched earlier (boundAt < w2's close) — Supervisor MUST NOT unbind or retire w1!
    const tW2Todo = new Date(nowMs - 12 * 60_000).toISOString();
    const tW1Claim = new Date(nowMs - 10 * 60_000).toISOString();
    await store.update((st) => {
      st.agents["防僵尸错戳-w1"] = { name: "防僵尸错戳-w1", role: "worker", status: "online", lastSeen: tW1Claim };
      st.tasks.push({
        id: 20,
        title: "T20 Cross-Agent Handover Task",
        status: "in_progress",
        assignee: "防僵尸错戳-w1",
        dependsOn: [],
        claimedAt: tW1Claim,
        progressAt: tW1Claim,
        updatedAt: tW1Claim,
        claimEpoch: 2,
        notes: [],
      });
      st.events.push({ id: 2, at: tW2Todo, by: "防僵尸错戳-w2", type: "task_todo", text: "防僵尸错戳-w2 marked #20 todo: handoff" });
    });

    // Case C1: legacy ops with missing boundAt (boundAt=0)
    const opsC = sup.store.readBoardOps(proj, swName);
    opsC.conversationIdByAgent["防僵尸错戳-w1"] = "c_legit_w1";
    delete opsC.conversationBoundAtByAgent["防僵尸错戳-w1"];
    sup.store.writeBoardOps(proj, swName, opsC);
    sup.bridge.listSidebar = async () => ({
      ok: true,
      user_interacting: false,
      idle_seconds: 60,
      entries: [
        { id: "c_fresh_w2", title: "Demo Task 19 修复", is_in_progress: true, is_ready: false, is_flagged: false },
        { id: "c_legit_w1", title: "Demo Parallel Dev", is_in_progress: false, is_ready: true, is_flagged: false },
      ],
    });
    await sup.runCycle({ force: false });
    const opsAfterC1 = sup.store.readBoardOps(proj, swName);
    assert.equal(opsAfterC1.conversationIdByAgent["防僵尸错戳-w1"], "c_legit_w1", "legacy w1 with boundAt=0 MUST NOT be unbound after w2's close");
    assert.equal(
      (opsAfterC1.retiredConversationsByTask["20"] || []).includes("c_legit_w1"),
      false,
      "legacy w1 MUST NOT be falsely retired for #20",
    );

    // Case C2: existing multi-task w1 whose boundAt predates w2's handoff by 40m
    opsAfterC1.conversationBoundAtByAgent["防僵尸错戳-w1"] = nowMs - 52 * 60_000;
    sup.store.writeBoardOps(proj, swName, opsAfterC1);
    await sup.runCycle({ force: false });
    const opsAfterC2 = sup.store.readBoardOps(proj, swName);
    assert.equal(opsAfterC2.conversationIdByAgent["防僵尸错戳-w1"], "c_legit_w1", "multi-task w1 launched before w2 handoff MUST NOT be unbound");
    assert.equal(
      (opsAfterC2.retiredConversationsByTask["20"] || []).includes("c_legit_w1"),
      false,
      "multi-task w1 MUST NOT be falsely retired for #20",
    );
  }

  // -------------------------------------------------------------------------
  // 14. Regression (120-step cap blind spot): a visibly stopped blue-dot chat
  //     whose workspace file was touched 2m ago MUST NOT be deferred for 15m!
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t14-120step-fast-inspect");
    const swName = "步数上限速查";
    const store = await openBoard(swName, proj);
    const twoMinAgoMs = Date.now() - 2 * 60_000;
    const recentFile = path.join(proj, "recent_edit.txt");
    fs.writeFileSync(recentFile, "edited 2m ago before hitting 120-step cap\n");
    fs.utimesSync(recentFile, new Date(twoMinAgoMs), new Date(twoMinAgoMs));

    const tenMinAgoIso = new Date(Date.now() - 10 * 60_000).toISOString();
    await store.update((st) => {
      st.goal = "120-step cap quick resume";
      st.project = proj;
      st.agents["步数上限速查-w1"] = { name: "步数上限速查-w1", role: "worker", status: "online", lastSeen: tenMinAgoIso };
      st.tasks.push({
        id: 11,
        title: "[W1][coder][T11] 120-step cap test",
        status: "in_progress",
        assignee: "步数上限速查-w1",
        dependsOn: [],
        claimedAt: tenMinAgoIso,
        progressAt: new Date(Date.now() - 40_000).toISOString(), // moved 40s ago (inside old 120s guard!)
        updatedAt: tenMinAgoIso,
        notes: [],
      });
    });

    let inspectCalls = 0;
    let replyCalls = 0;
    const sup = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      supervisorConfigPath: path.join(home, "sup-14.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: swName, project: proj, label: swName }],
      openStoreFn: async () => store,
      listWorktreeProcessesFn: () => [],
      llmDecideFn: async () => ({
        action: "send_reply",
        reply_text: "继续",
        confidence: 0.96,
        reason: "120-step turn cap reached, send 继续",
      }),
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({
          ok: true,
          user_interacting: false,
          idle_seconds: 60,
          entries: [{ id: "c_120", title: "【T11】Demo 步数上限速查-w1", is_in_progress: false, is_ready: true, is_flagged: false }],
        }),
        inspectChat: async () => {
          inspectCalls++;
          return {
            ok: true,
            is_streaming: false,
            has_composer: true,
            composer_draft_empty: true,
            last_assistant_reply: "已完成大部分实现，正准备跑测试时达到单次回复步数上限。",
            error_banner: "",
          };
        },
        sendReply: async () => {
          replyCalls++;
          return { ok: true, sent: true };
        },
      },
    });
    sup.config.enabled = true;
    sup.config.stoppedGraceSec = 0;

    const r14 = await sup.runCycle({ force: false });
    assert.equal(inspectCalls, 1, "visibly stopped blue-dot chat must NOT be skipped for 15m on 2m-old file mtime or 120s heartbeat guard");
    assert.equal(replyCalls, 1, "must send '继续' reply immediately once grace passes");
    assert.equal(r14.acted, true);
  }

  // -------------------------------------------------------------------------
  // 15. Regression (mark_done_and_clear 2nd 15m blind spot): a stopped chat
  //     hitting mark_done_and_clear with a 5m-old file mtime MUST nudge
  //     immediately instead of deferring for 15 minutes!
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t15-mark-done-fast-nudge");
    const swName = "停机速催单";
    const store = await openBoard(swName, proj);
    const fiveMinAgoMs = Date.now() - 5 * 60_000;
    const recentFile = path.join(proj, "T47.md");
    fs.writeFileSync(recentFile, "written 5m before chat stopped\n");
    fs.utimesSync(recentFile, new Date(fiveMinAgoMs), new Date(fiveMinAgoMs));

    const twentyMinAgoIso = new Date(Date.now() - 20 * 60_000).toISOString();
    await store.update((st) => {
      st.goal = "mark_done_and_clear 30s ws window";
      st.project = proj;
      st.agents["停机速催单-w1"] = { name: "停机速催单-w1", role: "worker", status: "online", lastSeen: twentyMinAgoIso };
      st.tasks.push({
        id: 47,
        title: "[W3][test-owner][T47] Stopped chat nudge test",
        status: "in_progress",
        assignee: "停机速催单-w1",
        dependsOn: [],
        claimedAt: twentyMinAgoIso,
        progressAt: twentyMinAgoIso,
        updatedAt: twentyMinAgoIso,
        notes: [],
      });
    });

    let nudgeCalls = 0;
    const sup = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      supervisorConfigPath: path.join(home, "sup-15.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: swName, project: proj, label: swName }],
      openStoreFn: async () => store,
      listWorktreeProcessesFn: () => [],
      llmDecideFn: async () => ({
        action: "mark_done_and_clear",
        confidence: 0.92,
        reason: "chat stopped after writing report",
      }),
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({
          ok: true,
          user_interacting: false,
          idle_seconds: 60,
          entries: [{ id: "c_47", title: "【T47】Demo 停机速催单-w1", is_in_progress: false, is_ready: false, is_flagged: false }],
        }),
        inspectChat: async () => ({
          ok: true,
          is_streaming: false,
          has_composer: true,
          composer_draft_empty: true,
          last_assistant_reply: "已完成全部文件修改和本地门禁验证，结果全绿。",
          error_banner: "",
        }),
        sendReply: async () => {
          nudgeCalls++;
          return { ok: true, sent: true };
        },
      },
    });
    sup.config.enabled = true;
    // Simulate grace period already elapsed for a non-blue-dot stopped chat
    sup.stoppedFirstSeen.set(`${path.basename(proj)}__${swName}#47@停机速催单-w1`, Date.now() - 60_000);

    const r15 = await sup.runCycle({ force: false });
    assert.equal(nudgeCalls, 1, "stopped chat with 5m-old file mtime must nudge immediately (not wait 15m)");
    assert.equal(r15.acted, true);
  }

  // -------------------------------------------------------------------------
  // 16. Regression (Systemic Blocked Handling):
  //     (a) Genuine blocked task (upstream E0277 compile error) is NOT falsely
  //         auto-requeued, AND surfaces an actionable Supervisor card (`blocked_task:`)
  //     (b) 1-click handover (_releaseTaskForHandover) works on `blocked` tasks too
  //     (c) Policy-deny blocked task mentioning "沙盒边界" in progress recap WITH
  //         leftover same-agent lock IS auto-requeued cleanly to todo!
  // -------------------------------------------------------------------------
  {
    const { home, proj } = mkEnv("t16-blocked-systemic");
    const swName = "阻塞系统化处理";
    const store = await openBoard(swName, proj);
    const nowIso = new Date().toISOString();
    await store.update((st) => {
      st.goal = "Systemic blocked handling";
      st.project = proj;
      st.agents["阻塞系统化处理-w1"] = { name: "阻塞系统化处理-w1", role: "worker", status: "offline", lastSeen: nowIso };
      st.agents["阻塞系统化处理-w2"] = { name: "阻塞系统化处理-w2", role: "worker", status: "offline", lastSeen: nowIso };
      st.tasks.push(
        {
          id: 48,
          title: "[W4][coder][T48] Upstream compile blocker",
          status: "blocked",
          assignee: "阻塞系统化处理-w1",
          dependsOn: [],
          updatedAt: nowIso,
          notes: [{ by: "阻塞系统化处理-w1", at: nowIso, text: "真实外部阻塞：上游移除 Deserialize 导致 observe_exp.rs:80 报 E0277，严禁越界改码。" }],
        },
        {
          id: 49,
          title: "[W3][test-owner][T49] Sandbox test policy deny",
          status: "blocked",
          assignee: "阻塞系统化处理-w2",
          dependsOn: [],
          updatedAt: nowIso,
          notes: [{ by: "阻塞系统化处理-w2", at: nowIso, text: "【检查点接力】沙盒边界单测已全绿，执行 codex-run 触发 POLICY_DECISION_DENY 停靠检查点等待干净新窗接力。" }],
        },
      );
      st.locks["crates/t49.rs"] = { by: "阻塞系统化处理-w2", taskId: 49, at: nowIso };
    });

    const launched = [];
    const sup = new SwarmSupervisor({
      homeDir: home,
      axConfigPath: path.join(home, "none.json"),
      supervisorConfigPath: path.join(home, "sup-16.json"),
      ignoreTempProjects: false,
      listBoardsFn: () => [{ swarm: swName, project: proj, label: swName }],
      openStoreFn: async () => store,
      launchFn: async (opts) => {
        launched.push(opts);
        return { ok: true, results: opts.workers.map((w) => ({ name: w.name, ok: true })) };
      },
      bridgeClient: {
        baseUrl: "http://127.0.0.1:56433",
        health: async () => ({ ok: true, authorized: true, launcher_lock_active: false }),
        listSidebar: async () => ({ ok: true, user_interacting: false, idle_seconds: 60, entries: [] }),
      },
    });
    sup.config.enabled = true;

    await sup.runCycle({ force: true });
    const stAfter = await store.view();
    const t48 = stAfter.tasks.find((t) => t.id === 48);
    const t49 = stAfter.tasks.find((t) => t.id === 49);
    assert.equal(t48.status, "blocked", "genuine upstream compile blocker #48 must stay blocked");
    assert.equal(t49.status, "todo", "policy-deny blocked task mentioning 沙盒边界 with same-agent lock must auto-requeue to todo");
    assert.equal(stAfter.locks["crates/t49.rs"], undefined, "same-agent leftover lock on auto-requeued #49 must be cleared");
    assert.equal(launched.length, 1, "wave_relay must immediately launch fresh worker for auto-requeued #49");
    assert.equal(launched[0].workers[0].taskId, 49);

    const cards = sup.store.readCards();
    const blkCard = cards.find((c) => c.taskId === 48 && String(c.dedupKey || "").startsWith("blocked_task:"));
    assert.ok(blkCard, "genuine blocked task #48 must surface an actionable blocked_task Supervisor card");
    assert.match(blkCard.recommendation, /--takeover/);

    // 1-click handover release MUST work on blocked task #48!
    const rel48 = await sup._releaseTaskForHandover(store, 48, "人工修复上游后一键接管", { reserveFor: "阻塞系统化处理-w9" });
    assert.equal(rel48.released, true, "_releaseTaskForHandover must release blocked tasks too");
    const t48AfterRel = (await store.view()).tasks.find((t) => t.id === 48);
    assert.equal(t48AfterRel.status, "todo");
    assert.equal(t48AfterRel.assignee, "阻塞系统化处理-w9");
  }

  console.log("supervisor_state_machine tests passed");
} finally {
  if (prevHome === undefined) delete process.env.SWARM_MCP_HOME;
  else process.env.SWARM_MCP_HOME = prevHome;
  if (prevNoWatcher === undefined) delete process.env.SWARM_NO_WATCHER;
  else process.env.SWARM_NO_WATCHER = prevNoWatcher;
  if (prevLauncherBin === undefined) delete process.env.SWARM_LAUNCHER_BIN;
  else process.env.SWARM_LAUNCHER_BIN = prevLauncherBin;
  if (prevBridgeUrl === undefined) delete process.env.SWARM_AX_BRIDGE_URL;
  else process.env.SWARM_AX_BRIDGE_URL = prevBridgeUrl;
  if (prevNoDash === undefined) delete process.env.SWARM_NO_DASHBOARD;
  else process.env.SWARM_NO_DASHBOARD = prevNoDash;
  if (prevNoNotify === undefined) delete process.env.SWARM_NO_NOTIFY;
  else process.env.SWARM_NO_NOTIFY = prevNoNotify;
  fs.rmSync(tmpRoot, { recursive: true, force: true });
}
