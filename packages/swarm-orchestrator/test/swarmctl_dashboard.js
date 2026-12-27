// Unit & HTTP integration tests for zero-MCP swarmctl, Stop-on-Idle cli prompts,
// CSRF-protected Dashboard POST /api/launch, and wave-completion notifications.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { runSwarmCtl } from "../src/swarmctl.js";
import { buildManagerPrompt, buildWorkerLaunchPrompt } from "../src/launcher.js";
import { createDashboardServer, evaluateWaveNotification, sortBoardsAsc } from "../src/dashboard.js";
import { snapshot } from "../src/server.js";
import { sanitizeSwarmName } from "../src/store.js";
import { swarmNamePrefix } from "../src/launch_cli.js";

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "swarmctl-test-"));
const prevHome = process.env.SWARM_MCP_HOME;
process.env.SWARM_MCP_HOME = path.join(tmp, ".swarm-mcp");
process.env.SWARM_NO_DASHBOARD = "1";
process.env.SWARM_NO_NOTIFY = "1";

const claimedTokens = new Map();

function flagVal(args, name) {
  for (let i = 0; i < args.length; i++) {
    if (args[i] === `--${name}` && i + 1 < args.length) return args[i + 1];
    if (args[i].startsWith(`--${name}=`)) return args[i].slice(name.length + 3);
  }
  return "";
}

async function rawCtl(args, stdinText = null) {
  let out = "";
  let err = "";
  const code = await runSwarmCtl(args, {
    stdout: { write: (s) => { out += s; } },
    stderr: { write: (s) => { err += s; } },
    stdinText,
  });
  return { code, out, err };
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
  const res = await rawCtl(finalArgs, stdinText);
  if (cmd === "claim" && res.code === 0) {
    const mTok = res.out.match(/ClaimToken\s*:\s*([a-f0-9]+)/i);
    const mTask = res.out.match(/TASK #(\d+)/);
    if (mTok && mTask) {
      claimedTokens.set(`${proj}|${sw}|${ag}|${mTask[1]}`, mTok[1]);
      claimedTokens.set(`${proj}|${sw}|${ag}|*`, mTok[1]);
    }
  } else if ((cmd === "done" || cmd === "update") && res.code === 0 && tid) {
    claimedTokens.delete(`${proj}|${sw}|${ag}|${tid}`);
    claimedTokens.delete(`${proj}|${sw}|${ag}|*`);
  }
  return res;
}

try {
  const proj = path.join(tmp, "repo");
  fs.mkdirSync(proj, { recursive: true });
  const base = ["--project", proj, "--swarm", "wave-demo"];

  // 1. Manager joins, sets note, batch-creates Wave 1 (#1, #2) + Wave 2 (#3 depends on $1,$2)
  {
    const j = await ctl(["join", ...base, "--agent", "manager", "--role", "manager", "--goal", "Zero-MCP Swarm"]);
    assert.equal(j.code, 0);
    assert.match(j.out, /\[SWARM_JOINED\]/);

    const ns = await ctl(["note-set", ...base, "--agent", "manager", "--key", "contract", "--value", "Use gbatch only"]);
    assert.equal(ns.code, 0);

    const tasksJson = JSON.stringify([
      { title: "Wave1 A", description: "Edit a.ts", priority: "high" },
      { title: "Wave1 B", description: "Edit b.ts", priority: "normal" },
      { title: "Wave2 Verify", description: "Run tests", depends_on: ["$1", "$2"] },
    ]);
    const cr = await ctl(["create", ...base, "--agent", "manager"], tasksJson);
    assert.equal(cr.code, 0);
    assert.match(cr.out, /runnable_now=2/);
    assert.match(cr.out, /STOP THIS TURN NOW/);
  }

  // 2. Worker 1 & Worker 2 claim Wave 1 tasks; Worker 3 gets [SWARM_IDLE] immediately (0 polling)
  {
    const c1 = await ctl(["claim", ...base, "--agent", "w1"]);
    assert.equal(c1.code, 0);
    assert.match(c1.out, /TASK #1 .*Wave1 A/);
    assert.match(c1.out, /Use gbatch only/);

    const c2 = await ctl(["claim", ...base, "--agent", "w2"]);
    assert.equal(c2.code, 0);
    assert.match(c2.out, /TASK #2 .*Wave1 B/);

    const c3 = await ctl(["claim", ...base, "--agent", "w3"]);
    assert.equal(c3.code, 0);
    assert.match(c3.out, /\[SWARM_IDLE\]/);
    assert.match(c3.out, /STOP THIS TURN IMMEDIATELY/);
  }

  // 3. File lock conflict enforcement + auto-unlock on done + Wave 2 unlock
  {
    const l1 = await ctl(["lock", ...base, "--agent", "w1", "--task", "1", "src/a.ts"]);
    assert.equal(l1.code, 0);
    const l2 = await ctl(["lock", ...base, "--agent", "w2", "--task", "2", "src/a.ts"]);
    assert.equal(l2.code, 1);
    assert.match(l2.out, /SWARM_LOCK_CONFLICT/);

    const d1 = await ctl(["done", ...base, "--agent", "w1", "--task", "1", "--summary", "a.ts done"]);
    assert.equal(d1.code, 0);
    assert.match(d1.out, /unlocked=1/);
    assert.match(d1.out, /NEXT_RUNNABLE=0/);

    const d2 = await ctl(["done", ...base, "--agent", "w2", "--task", "2", "--summary", "b.ts done"]);
    assert.equal(d2.code, 0);
    // Task #3 is now unlocked!
    assert.match(d2.out, /NEXT_RUNNABLE=1/);
  }

  // 4. Zero-MCP cli launch prompts contain swarmctl + gbatch + Stop-on-Idle, worktree/shared isolation rules, and NO MCP polling
  {
    const wp = buildWorkerLaunchPrompt({ name: "w1", role: "worker", project: proj, swarm: "wave-demo", mode: "cli" });
    assert.match(wp, /swarmctl claim/);
    assert.match(wp, /\[SWARM_IDLE\]/);
    assert.match(wp, /gbatch/);
    assert.match(wp, /WORKTREE ISOLATION: ACTIVE/);
    assert.match(wp, /WorktreePath/);
    assert.match(wp, /\[SWARM_MERGE_CONFLICT\]/);
    assert.match(wp, /devbox\.py lint-files/);
    assert.match(wp, /devbox\.py check <slice-id> --strict/);
    assert.doesNotMatch(wp, /swarm_join\(/);
    assert.doesNotMatch(wp, /swarm_inbox/);

    const wpWt = buildWorkerLaunchPrompt({
      name: "w1",
      role: "worker",
      project: proj,
      swarm: "wave-demo",
      mode: "cli",
      isolationMode: "worktree",
    });
    assert.match(wpWt, /WORKTREE ISOLATION: ACTIVE/);
    assert.match(wpWt, /git -C "<WorktreePath>" merge <baseBranch>/);

    const wpShared = buildWorkerLaunchPrompt({
      name: "w2",
      role: "worker",
      project: proj,
      swarm: "wave-demo",
      mode: "cli",
      isolationMode: "shared",
    });
    assert.doesNotMatch(wpShared, /WORKTREE ISOLATION: ACTIVE/);
    assert.match(wpShared, /shared/);
    assert.match(wpShared, /swarmctl lock/);
    assert.match(wpShared, /devbox\.py lint-files/);
    assert.match(wpShared, /devbox\.py check --strict/);
    assert.match(wpShared, /TOCTOU/);

    const mp = buildManagerPrompt({ project: proj, swarm: "wave-demo", goal: "Refactor" });
    assert.match(mp, /swarmctl create/);
    assert.match(mp, /IMMEDIATELY STOP THIS TURN/);
  }

  // 5. Pure wave-notification transition checks
  {
    const s0 = { total: 3, done: 0, inProgress: 2, review: 0, blocked: 0, runnable: 0, waitingDeps: 1 };
    const s1 = { total: 3, done: 2, inProgress: 0, review: 0, blocked: 0, runnable: 1, waitingDeps: 0 };
    const s2 = { total: 3, done: 3, inProgress: 0, review: 0, blocked: 0, runnable: 0, waitingDeps: 0 };
    const sBlk = { total: 3, done: 0, inProgress: 1, review: 0, blocked: 1, runnable: 0, waitingDeps: 1 };

    assert.equal(evaluateWaveNotification("demo", null, s0), null); // no startup spam
    assert.match(evaluateWaveNotification("demo", s0, s1).key, /^wave_ready:/);
    assert.match(evaluateWaveNotification("demo", s1, s2).key, /^all_done:/);
    assert.match(evaluateWaveNotification("demo", s0, sBlk).key, /^blocked:/);
  }

  // 6. Dashboard HTTP server: CSRF protection, Host/Origin check, auto-count wave launch
  {
    let capturedLaunch = null;
    const { server, csrfToken } = await createDashboardServer({
      enableWatcher: false,
      launchFn: async (opts) => {
        capturedLaunch = opts;
        return {
          ok: true,
          code: "OK",
          message: "Mock launched",
          results: opts.workers.map((w) => ({ name: w.name, pasted: true, submitted: true, status: "launched" })),
          prompts: opts.workers.map((w) => ({ name: w.name, prompt: "mock" })),
        };
      },
      probeFn: async () => ({ ok: true, accessibilityTrusted: true, geminiRunning: true }),
    });
    await new Promise((r) => server.listen(0, "127.0.0.1", r));
    const port = server.address().port;
    const baseUrl = `http://127.0.0.1:${port}`;

    try {
      // HTML injects CSRF token and Dispatch Bar (without redundant copyMgrBtn)
      const html = await (await fetch(`${baseUrl}/`)).text();
      assert.ok(html.includes(csrfToken), "CSRF token should be embedded in HTML");
      assert.match(html, /启动本波/);
      assert.match(html, /<option value="15">15 个窗口<\/option>/);
      assert.doesNotMatch(html, /copyMgrBtn/);

      // GET /api returns wave.runnable=1 (#3 is unlocked!), default isolationMode="worktree", and managerPrompt
      const api = await (await fetch(`${baseUrl}/api?swarm=wave-demo&project=${encodeURIComponent(proj)}`)).json();
      assert.equal(api.wave.runnable, 1);
      assert.equal(api.isolationMode, "worktree");
      assert.equal(api.isolationSource, "default");
      assert.equal(api.isolationExplicit, null);
      assert.match(api.managerPrompt, /swarmctl create/);

      // POST /api/launch WITHOUT CSRF token -> 403
      const noTok = await fetch(`${baseUrl}/api/launch`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ swarm: "wave-demo", project: proj }),
      });
      assert.equal(noTok.status, 403);

      // POST /api/launch WITH evil Origin -> 403
      const badOrig = await fetch(`${baseUrl}/api/launch`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-swarm-token": csrfToken, origin: "https://evil.example" },
        body: JSON.stringify({ swarm: "wave-demo", project: proj }),
      });
      assert.equal(badOrig.status, 403);

      // POST /api/launch WITH invalid count 16 -> 400
      const badCnt = await fetch(`${baseUrl}/api/launch`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-swarm-token": csrfToken },
        body: JSON.stringify({ swarm: "wave-demo", project: proj, count: 16 }),
      });
      assert.equal(badCnt.status, 400);

      // POST /api/launch WITH valid manual count 15 -> 200
      const ok15 = await fetch(`${baseUrl}/api/launch`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-swarm-token": csrfToken },
        body: JSON.stringify({ swarm: "wave-demo", project: proj, count: 15, role: "worker", dryRun: true }),
      });
      assert.equal(ok15.status, 200);
      assert.equal((await ok15.json()).launchedNames.length, 15);

      // POST /api/launch VALID auto count -> 200, launches 1 worker in cli mode
      const okRes = await fetch(`${baseUrl}/api/launch`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-swarm-token": csrfToken },
        body: JSON.stringify({ swarm: "wave-demo", project: proj, count: "auto", role: "worker" }),
      });
      assert.equal(okRes.status, 200);
      const okBody = await okRes.json();
      assert.equal(okBody.ok, true);
      assert.equal(okBody.mode, "cli");
      assert.equal(capturedLaunch.workers.length, 1);
      assert.equal(capturedLaunch.mode, "cli");
      assert.equal(capturedLaunch.isolationMode, "worktree");

      // POST /api/board/isolation CSRF + validation + toggle worktree <-> shared + reset via auto
      const isoNoCsrf = await fetch(`${baseUrl}/api/board/isolation`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ swarm: "wave-demo", project: proj, mode: "shared" }),
      });
      assert.equal(isoNoCsrf.status, 403);

      const isoInvalid = await fetch(`${baseUrl}/api/board/isolation`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-swarm-token": csrfToken },
        body: JSON.stringify({ swarm: "wave-demo", project: proj, mode: "bogus" }),
      });
      assert.equal(isoInvalid.status, 400);

      const isoShared = await (await fetch(`${baseUrl}/api/board/isolation`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-swarm-token": csrfToken },
        body: JSON.stringify({ swarm: "wave-demo", project: proj, mode: "shared" }),
      })).json();
      assert.equal(isoShared.ok, true);
      assert.equal(isoShared.isolationMode, "shared");
      assert.equal(isoShared.isolationSource, "explicit");
      assert.equal(isoShared.isolationExplicit, "shared");

      const apiShared = await (await fetch(`${baseUrl}/api?swarm=wave-demo&project=${encodeURIComponent(proj)}`)).json();
      assert.equal(apiShared.isolationMode, "shared");
      assert.equal(apiShared.isolationSource, "explicit");

      // Launch after switching to shared must forward isolationMode="shared"
      const sharedLaunch = await fetch(`${baseUrl}/api/launch`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-swarm-token": csrfToken },
        body: JSON.stringify({ swarm: "wave-demo", project: proj, count: 1, role: "worker" }),
      });
      assert.equal(sharedLaunch.status, 200);
      assert.equal(capturedLaunch.isolationMode, "shared");

      const isoExplicitWt = await (await fetch(`${baseUrl}/api/board/isolation`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-swarm-token": csrfToken },
        body: JSON.stringify({ swarm: "wave-demo", project: proj, mode: "worktree" }),
      })).json();
      assert.equal(isoExplicitWt.ok, true);
      assert.equal(isoExplicitWt.isolationMode, "worktree");
      assert.equal(isoExplicitWt.isolationSource, "explicit");
      assert.equal(isoExplicitWt.isolationExplicit, "worktree");

      const isoAuto = await (await fetch(`${baseUrl}/api/board/isolation`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-swarm-token": csrfToken },
        body: JSON.stringify({ swarm: "wave-demo", project: proj, mode: "auto" }),
      })).json();
      assert.equal(isoAuto.ok, true);
      assert.equal(isoAuto.isolationMode, "worktree");
      assert.equal(isoAuto.isolationSource, "default");
      assert.equal(isoAuto.isolationExplicit, null);

      const apiReset = await (await fetch(`${baseUrl}/api?swarm=wave-demo&project=${encodeURIComponent(proj)}`)).json();
      assert.equal(apiReset.isolationMode, "worktree");
      assert.equal(apiReset.isolationSource, "default");

      // 7. Native Chinese board name end-to-end (never stripped back to "default")
      assert.equal(sanitizeSwarmName("支付模块重构"), "支付模块重构");
      assert.equal(sanitizeSwarmName("../用户 认证/优化"), "用户-认证-优化");
      assert.equal(swarmNamePrefix("支付模块重构", "worker"), "支付模块重构-w");
      const defMgrPrompt = buildManagerPrompt({ project: proj, swarm: "default" });
      assert.match(defMgrPrompt, /NEVER use "--swarm default"/);
      assert.match(defMgrPrompt, /<本次任务中文名>/);

      const cnBase = ["--project", proj, "--swarm", "支付模块重构"];
      const cnJoin = await ctl(["join", ...cnBase, "--agent", "manager", "--role", "manager", "--goal", "重构支付主链路"]);
      assert.equal(cnJoin.code, 0);
      assert.match(cnJoin.out, /swarm=支付模块重构/);
      assert.ok(fs.existsSync(path.join(proj, ".swarm", "支付模块重构.json")));
      const cnCreate = await ctl(["create", ...cnBase, "--agent", "manager", "--title", "拆分子模块"]);
      assert.equal(cnCreate.code, 0);

      const cnApi = await (await fetch(`${baseUrl}/api?swarm=${encodeURIComponent("支付模块重构")}&project=${encodeURIComponent(proj)}`)).json();
      assert.equal(cnApi.swarm, "支付模块重构");
      assert.equal(cnApi.wave.runnable, 1);
      assert.match(cnApi.managerPrompt, /--swarm "支付模块重构"/);

      const cnLaunch = await (await fetch(`${baseUrl}/api/launch`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-swarm-token": csrfToken },
        body: JSON.stringify({ swarm: "支付模块重构", project: proj, count: "auto", role: "worker" }),
      })).json();
      assert.equal(cnLaunch.ok, true);
      assert.deepEqual(cnLaunch.launchedNames, ["支付模块重构-w1"]);

      // 8. Live-scan discovers boards created inside Seatbelt sandbox (not in projects.json) and filters internal metadata files
      fs.writeFileSync(
        path.join(proj, ".swarm", "沙箱新建看板.json"),
        JSON.stringify({ swarm: "沙箱新建看板", project: proj, createdAt: new Date().toISOString(), seq: { task: 0, message: 0, event: 0 }, agents: {}, tasks: [], messages: [], events: [], notes: {}, locks: {} }),
      );
      const boardsList = await (await fetch(`${baseUrl}/api/boards`)).json();
      assert.ok(boardsList.some((b) => b.swarm === "沙箱新建看板"), "Live-scan must discover sandbox-created board");
      assert.ok(!boardsList.some((b) => b.swarm === "projects"), "Internal projects.json must never appear as a global board");

      // 9. Cross-board active file lock guard (fail-closed on live conflict, --allow-shared opt-in, ignore done/finished/stale)
      const boardABase = ["--project", proj, "--swarm", "看板A"];
      const boardBBase = ["--project", proj, "--swarm", "看板B"];
      await ctl(["join", ...boardABase, "--agent", "manager", "--role", "manager", "--goal", "A"]);
      await ctl(["create", ...boardABase, "--agent", "manager", "--title", "Edit shared test"]);
      await ctl(["claim", ...boardABase, "--agent", "a-w1"]);
      const lockA = await ctl(["lock", ...boardABase, "--agent", "a-w1", "--task", "1", "src/shared.test.tsx"]);
      assert.equal(lockA.code, 0);

      await ctl(["join", ...boardBBase, "--agent", "manager", "--role", "manager", "--goal", "B"]);
      await ctl(["create", ...boardBBase, "--agent", "manager", "--title", "Also edit shared test"]);
      await ctl(["claim", ...boardBBase, "--agent", "b-w1"]);

      // Active conflict on another unfinished board -> REFUSED (atomic: clean.ts not half-locked!)
      const lockBBlocked = await ctl(["lock", ...boardBBase, "--agent", "b-w1", "--task", "1", "src/clean.ts", "src/shared.test.tsx"]);
      assert.equal(lockBBlocked.code, 1, "active cross-board lock must be blocked by default");
      assert.match(lockBBlocked.out, /Cross-board active lock conflict/);
      assert.match(lockBBlocked.out, /看板a\/a-w1#1/i);
      const boardBJson1 = JSON.parse(fs.readFileSync(path.join(proj, ".swarm", "看板b.json"), "utf8"));
      assert.equal(Object.keys(boardBJson1.locks || {}).length, 0, "failed lock must not partially lock other files");

      // Explicit --allow-shared opt-in succeeds and records sharedWith
      const lockBShared = await ctl(["lock", ...boardBBase, "--agent", "b-w1", "--task", "1", "--allow-shared", "src/shared.test.tsx"]);
      assert.equal(lockBShared.code, 0);
      assert.match(lockBShared.out, /shared-override with 看板a\/a-w1/i);
      const boardBJson2 = JSON.parse(fs.readFileSync(path.join(proj, ".swarm", "看板b.json"), "utf8"));
      assert.deepEqual(boardBJson2.locks["src/shared.test.tsx"].sharedWith, ["看板a/a-w1#1"]);
      await ctl(["unlock", ...boardBBase, "--agent", "b-w1"]);

      // Stale zombie lock (>90m old) on another board -> MUST NOT deadlock live board
      const zombiePath = path.join(proj, ".swarm", "僵尸看板.json");
      const oldIso = new Date(Date.now() - 120 * 60_000).toISOString();
      fs.writeFileSync(
        zombiePath,
        JSON.stringify({
          swarm: "僵尸看板",
          project: proj,
          createdAt: oldIso,
          seq: { task: 1, message: 0, event: 0 },
          agents: { "z-w1": { name: "z-w1", role: "worker", lastSeen: oldIso } },
          tasks: [{ id: 1, title: "Old", status: "in_progress", assignee: "z-w1", updatedAt: oldIso, dependsOn: [] }],
          messages: [],
          events: [],
          notes: {},
          locks: { "src/zombie-only.ts": { by: "z-w1", taskId: 1, at: oldIso } },
        }),
      );
      const lockZombieOk = await ctl(["lock", ...boardBBase, "--agent", "b-w1", "--task", "1", "src/zombie-only.ts"]);
      assert.equal(lockZombieOk.code, 0, "stale >90m zombie lock must not block active boards");

      // Once Board A finishes its task -> Board B can lock cleanly without --allow-shared
      await ctl(["done", ...boardABase, "--agent", "a-w1", "--task", "1", "--summary", "done"]);
      const lockBAfterDone = await ctl(["lock", ...boardBBase, "--agent", "b-w1", "--task", "1", "src/shared.test.tsx"]);
      assert.equal(lockBAfterDone.code, 0);

      // 10. Dashboard boards ascending sort order (0% active -> 0% idle -> 25% -> 92% -> 100% -> 100% ✓ -> empty global)
      const sorted = sortBoardsAsc([
        { baseLabel: "default (global)", total: 0, percent: 0, finished: false, activeRunning: 0, inProgress: 0, done: 0 },
        { baseLabel: "done-fin", total: 10, percent: 100, finished: true, activeRunning: 0, inProgress: 0, done: 10 },
        { baseLabel: "mid-92", total: 13, percent: 92, finished: false, activeRunning: 0, inProgress: 0, done: 12 },
        { baseLabel: "zero-idle", total: 5, percent: 0, finished: false, activeRunning: 0, inProgress: 0, done: 0 },
        { baseLabel: "done-unfin", total: 9, percent: 100, finished: false, activeRunning: 0, inProgress: 0, done: 9 },
        { baseLabel: "mid-25", total: 4, percent: 25, finished: false, activeRunning: 2, inProgress: 2, done: 1 },
        { baseLabel: "zero-run", total: 6, percent: 0, finished: false, activeRunning: 4, inProgress: 4, done: 0 },
      ]);
      assert.deepEqual(
        sorted.map((x) => x.baseLabel),
        ["zero-run", "zero-idle", "mid-25", "mid-92", "done-unfin", "done-fin", "default (global)"],
      );

      // 11. Multi-project switcher UI, workspace auto-discovery (Seatbelt sandbox), /api/projects/add & broken-URL guard
      assert.match(html, /id="projectSel"/, "HTML must include Project switcher dropdown");
      assert.match(html, /id="addProjectBtn"/, "HTML must include + 项目 button");

      // Broken Markdown URL pasted into ?project= must return 400 and NEVER create a bogus directory
      const badProjPath = path.join(tmp, "fake](http://127.0.0.1:56432/?swarm=x");
      const badApi = await fetch(`${baseUrl}/api?swarm=x&project=${encodeURIComponent(badProjPath)}`);
      assert.equal(badApi.status, 400, "malformed nonexistent ?project= must fail with 400");
      assert.equal(fs.existsSync(badProjPath), false, "malformed ?project= must NEVER create directory on disk");

      // Auto-discover a brand-new sibling project under SWARM_SCAN_ROOTS without it ever being in projects.json
      const wsParent = path.join(tmp, "ws-parent");
      const otherProj = path.join(wsParent, "新项目B");
      fs.mkdirSync(path.join(otherProj, ".swarm"), { recursive: true });
      fs.writeFileSync(
        path.join(otherProj, ".swarm", "新项目看板.json"),
        JSON.stringify({ swarm: "新项目看板", project: otherProj, createdAt: new Date().toISOString(), seq: { task: 1, message: 0, event: 0 }, agents: {}, tasks: [{ id: 1, title: "Init", status: "todo", dependsOn: [] }], messages: [], events: [], notes: {}, locks: {} }),
      );
      const prevScan = process.env.SWARM_SCAN_ROOTS;
      process.env.SWARM_SCAN_ROOTS = wsParent;
      try {
        const discBoards = await (await fetch(`${baseUrl}/api/boards`)).json();
        assert.ok(discBoards.some((b) => b.swarm === "新项目看板"), "SWARM_SCAN_ROOTS must auto-discover sandboxed sibling project board");
      } finally {
        if (prevScan === undefined) delete process.env.SWARM_SCAN_ROOTS;
        else process.env.SWARM_SCAN_ROOTS = prevScan;
      }

      // POST /api/projects/add registers custom project directory with CSRF protection
      const customProj = path.join(tmp, "custom-proj-c");
      fs.mkdirSync(path.join(customProj, ".swarm"), { recursive: true });
      fs.writeFileSync(
        path.join(customProj, ".swarm", "定制看板.json"),
        JSON.stringify({ swarm: "定制看板", project: customProj, createdAt: new Date().toISOString(), seq: { task: 0, message: 0, event: 0 }, agents: {}, tasks: [], messages: [], events: [], notes: {}, locks: {} }),
      );
      const addNoCsrf = await fetch(`${baseUrl}/api/projects/add`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ path: customProj }),
      });
      assert.equal(addNoCsrf.status, 403);
      const addOk = await fetch(`${baseUrl}/api/projects/add`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-swarm-token": csrfToken },
        body: JSON.stringify({ path: customProj }),
      });
      assert.equal(addOk.status, 200);
      const addBody = await addOk.json();
      assert.equal(addBody.ok, true);
      assert.ok(addBody.projectBoards.some((b) => b.swarm === "定制看板"));
    } finally {
      server.close();
    }
  }

  // 12. Fail-closed `swarmctl finish` guard: block workers/reviewers (even with --force) and open tasks unless manager passes --force
  {
    const finBase = ["--project", proj, "--swarm", "结项门禁测试"];
    await ctl(["join", ...finBase, "--agent", "manager", "--role", "manager", "--goal", "Verify finish guard"]);
    await ctl(["create", ...finBase, "--agent", "manager", "--title", "Task A"]);
    await ctl(["create", ...finBase, "--agent", "manager", "--title", "Task B", "--depends", "1"]);
    await ctl(["claim", ...finBase, "--agent", "guard-w1"]);
    await ctl(["join", ...finBase, "--agent", "rev-1", "--role", "reviewer"]);

    const finPath = path.join(proj, ".swarm", "结项门禁测试.json");
    const readFin = () => JSON.parse(fs.readFileSync(finPath, "utf8"));

    // 12a. Registered worker refused (normal & --force)
    const wRefused = await ctl(["finish", ...finBase, "--agent", "guard-w1", "--summary", "accident"]);
    assert.equal(wRefused.code, 1, "worker must be refused from calling swarmctl finish");
    assert.match(wRefused.out, /SWARM_FINISH_REFUSED/);
    assert.equal(readFin().finishedAt, undefined, "refused worker finish must not set finishedAt");

    const wForceRefused = await ctl(["finish", ...finBase, "--agent", "guard-w1", "--force", "--summary", "force-accident"]);
    assert.equal(wForceRefused.code, 1, "worker must NOT bypass finish role guard even with --force");
    assert.equal(readFin().finishedAt, undefined);

    // 12b. Unregistered worker-named caller refused
    const unregW = await ctl(["finish", ...finBase, "--agent", "guard-w9", "--summary", "unregistered worker"]);
    assert.equal(unregW.code, 1, "unregistered -wN agent name must be refused");
    assert.equal(readFin().finishedAt, undefined);

    // 12c. Registered reviewer refused
    const revRefused = await ctl(["finish", ...finBase, "--agent", "rev-1", "--summary", "reviewer"]);
    assert.equal(revRefused.code, 1, "reviewer must be refused from calling swarmctl finish");
    assert.equal(readFin().finishedAt, undefined);

    // 12d. Manager refused while open tasks remain (without --force)
    const mgrOpenRefused = await ctl(["finish", ...finBase, "--agent", "manager", "--summary", "too early"]);
    assert.equal(mgrOpenRefused.code, 1, "manager must be refused when open tasks remain without --force");
    assert.match(mgrOpenRefused.out, /SWARM_FINISH_REFUSED/);
    assert.match(mgrOpenRefused.out, /#1 \[in_progress\]/);
    assert.match(mgrOpenRefused.out, /#2 \[todo\]/);
    assert.equal(readFin().finishedAt, undefined);

    // 12e. Complete #1 and cancel #2 -> manager finish succeeds cleanly
    await ctl(["done", ...finBase, "--agent", "guard-w1", "--task", "1", "--summary", "done #1"]);
    await ctl(["done", ...finBase, "--agent", "manager", "--task", "2", "--status", "cancelled", "--summary", "not needed"]);
    const mgrOk = await ctl(["finish", ...finBase, "--agent", "manager", "--summary", "all done"]);
    assert.equal(mgrOk.code, 0, "manager finish must succeed once all tasks are done/cancelled");
    assert.match(mgrOk.out, /SWARM_FINISHED/);
    assert.ok(readFin().finishedAt, "manager finish must set finishedAt");

    // 12f. Manager explicit --force closes a board with open tasks
    const forceBase = ["--project", proj, "--swarm", "强制结项测试"];
    await ctl(["join", ...forceBase, "--agent", "boss", "--role", "manager", "--goal", "Force close"]);
    await ctl(["create", ...forceBase, "--agent", "boss", "--title", "Still open"]);
    const mgrForceOk = await ctl(["finish", ...forceBase, "--agent", "boss", "--force", "--summary", "early close"]);
    assert.equal(mgrForceOk.code, 0, "manager with --force must be allowed to close early");
    const forceState = JSON.parse(fs.readFileSync(path.join(proj, ".swarm", "强制结项测试.json"), "utf8"));
    assert.ok(forceState.finishedAt);
    assert.ok(forceState.events.some((e) => e.type === "finish" && e.text.includes("--force with 1 open")));
  }

  // 13. Stop-on-Idle swarmctl presence & live AX sidebar streaming merge (no false STOPPED/NEEDS ATTENTION alerts)
  {
    const nowMs = Date.now();
    const isoAgo = (min) => new Date(nowMs - min * 60_000).toISOString();
    const mockState = {
      swarm: "实跑态校验",
      goal: "Verify live presence",
      project: proj,
      round: 1,
      createdAt: isoAgo(180),
      rev: 1,
      seq: { task: 2, message: 0, event: 0 },
      agents: {
        manager: { name: "manager", role: "manager", client: "swarmctl", status: "online", joinedAt: isoAgo(180), lastSeen: isoAgo(159) },
        "board-mgr-1": { name: "board-mgr-1", role: "manager", client: "swarmctl", status: "online", joinedAt: isoAgo(5), lastSeen: isoAgo(4) },
        "board-w1": { name: "board-w1", role: "worker", client: "swarmctl", status: "online", joinedAt: isoAgo(30), lastSeen: isoAgo(15) },
        "board-w2": { name: "board-w2", role: "worker", client: "swarmctl", status: "online", joinedAt: isoAgo(30), lastSeen: isoAgo(15) },
        "mcp-legacy": { name: "mcp-legacy", role: "worker", client: "Claude Code", status: "online", joinedAt: isoAgo(10), lastSeen: isoAgo(5) },
      },
      tasks: [
        { id: 1, title: "Streaming worker task", status: "in_progress", assignee: "board-w1", progress: 40, dependsOn: [], createdAt: isoAgo(30), claimedAt: isoAgo(30), progressAt: isoAgo(15), updatedAt: isoAgo(15), notes: [] },
        { id: 2, title: "Actually stalled worker task", status: "in_progress", assignee: "board-w2", progress: 40, dependsOn: [], createdAt: isoAgo(30), claimedAt: isoAgo(30), progressAt: isoAgo(15), updatedAt: isoAgo(15), notes: [] },
      ],
      locks: {},
      notes: {},
      messages: [],
      events: [],
    };

    const snap = snapshot(mockState, { sidebarFresh: true, streamingAgents: new Set(["board-mgr-1", "board-w1"]) });
    const byName = Object.fromEntries(snap.agents.map((a) => [a.name, a]));

    // Stop-on-Idle initial manager (idle 159m) -> standby/left, ZERO alert
    assert.equal(byName["manager"].presence, "left");
    assert.match(byName["manager"].state, /standby \(stop-on-idle\)/);
    assert.ok(!snap.alerts.some((a) => a.startsWith("manager ")), "stop-on-idle initial manager must not raise NEEDS ATTENTION");

    // Closeout manager actively streaming in Gemini (4m since last swarmctl call) -> WORKING, ZERO alert
    assert.equal(byName["board-mgr-1"].presence, "working");
    assert.equal(byName["board-mgr-1"].liveStreaming, true);
    assert.match(byName["board-mgr-1"].state, /running in live chat/);
    assert.ok(!snap.alerts.some((a) => a.includes("board-mgr-1")), "streaming closeout manager must not raise NEEDS ATTENTION");

    // Streaming worker quiet 15m -> WORKING, ZERO stall alert
    assert.equal(byName["board-w1"].presence, "working");
    assert.equal(byName["board-w1"].liveStreaming, true);
    assert.ok(!snap.alerts.some((a) => a.includes("board-w1")), "live-streaming worker must not raise false stall alert");

    // Non-streaming worker holding task quiet 15m -> real stall alert STILL preserved
    assert.ok(snap.alerts.some((a) => a.includes("board-w2") && a.includes("#2")), "genuinely stalled worker must keep stall alert");

    // Legacy MCP agent quiet 5m -> STILL flagged stopped with alert (backward compatibility)
    assert.equal(byName["mcp-legacy"].presence, "stopped");
    assert.ok(snap.alerts.some((a) => a.includes("mcp-legacy") && a.includes("stopped responding")));

    // End-to-end getBoardLiveAgents + /api enrichment + generic-name guard
    const srvInfo = await createDashboardServer({
      port: 0,
      enableWatcher: false,
      enableSupervisor: false,
    });
    const coord = srvInfo.supervisor;
    try {
      const ops = coord.store.readBoardOps(proj, "实跑态校验");
      ops.conversationIdByAgent = { "board-mgr-1": "sidebar.conversation.c_live_mgr" };
      coord.store.writeBoardOps(proj, "实跑态校验", ops);
      coord.lastBridgeHealth = { ok: true, authorized: true };
      coord.lastSidebarAt = nowMs;
      coord.lastSidebarEntries = [
        { id: "sidebar.conversation.c_live_mgr", title: "项目波次收官验收", is_in_progress: true },
        { id: "sidebar.conversation.c_other", title: "Password Manager App", is_in_progress: true },
      ];
      const liveInfo = coord.getBoardLiveAgents(proj, "实跑态校验", mockState, nowMs);
      assert.equal(liveInfo.sidebarFresh, true);
      assert.equal(liveInfo.streamingAgents.has("board-mgr-1"), true, "bound closeout manager must be detected as live streaming");
      assert.equal(liveInfo.streamingAgents.has("manager"), false, "generic 'manager' must not falsely match unrelated chat title");
    } finally {
      srvInfo.server.close();
    }
  }

  // ---- Review Hard Gate, Dashboard Require-Review Toggle, and Inter-Agent Messaging ----
  {
    const revBase = ["--project", proj, "--swarm", "review-gate-demo"];
    assert.equal((await ctl(["join", ...revBase, "--agent", "mgr", "--role", "manager", "--goal", "Review gate E2E"])).code, 0);
    assert.equal((await ctl(["create", ...revBase, "--agent", "mgr", "--title", "Implement feature X"])).code, 0);
    assert.equal((await ctl(["create", ...revBase, "--agent", "mgr", "--title", "Downstream feature Y", "--depends", "1"])).code, 0);

    // 1) Auto-detection from shared board notes enables review gate automatically
    assert.equal(
      (await ctl(["note-set", ...revBase, "--agent", "mgr", "--key", "00_rules", "--value", "All workers must run 外部Harness审查 before done."])).code,
      0,
    );
    const cfgAuto = await ctl(["config", ...revBase, "--json"]);
    assert.equal(cfgAuto.code, 0);
    assert.equal(JSON.parse(cfgAuto.out).requireReview, true);
    assert.equal(JSON.parse(cfgAuto.out).requireReviewSource, "notes");

    // 2) Claim shows REVIEW GATE: REQUIRED
    const claim1 = await ctl(["claim", ...revBase, "--agent", "w1"]);
    assert.equal(claim1.code, 0);
    assert.match(claim1.out, /REVIEW GATE: REQUIRED/);
    assert.equal((await ctl(["lock", ...revBase, "--agent", "w1", "--task", "1", "src/x.js"])).code, 0);

    // 3) Attempting done without --review or with self placeholder -> REJECTED (exit 1), locks preserved!
    const rejMissing = await ctl(["done", ...revBase, "--agent", "w1", "--task", "1", "--summary", "tests green"]);
    assert.equal(rejMissing.code, 1);
    assert.match(rejMissing.out, /\[SWARM_REVIEW_REQUIRED\]/);

    const rejSelf = await ctl(["done", ...revBase, "--agent", "w1", "--task", "1", "--review", "PASS", "--review-ref", "self", "--summary", "self reviewed"]);
    assert.equal(rejSelf.code, 1);
    assert.match(rejSelf.out, /\[SWARM_REVIEW_REQUIRED\]/);

    // Verify task is still in_progress and lock is still held
    const stMid = JSON.parse((await ctl(["status", ...revBase, "--json"])).out);
    assert.equal(stMid.tasks.find((t) => t.id === 1).status, "in_progress");
    assert.equal(stMid.locks.length, 1);

    // 4) Peer broadcast piggyback: another worker broadcasts while w1 is working -> w1 receives on `progress`!
    assert.equal((await ctl(["msg", ...revBase, "--agent", "mgr", "--to", "*", "--text", "API schema v2 frozen"])).code, 0);
    const prog1 = await ctl(["progress", ...revBase, "--agent", "w1", "--task", "1", "--pct", "80"]);
    assert.equal(prog1.code, 0);
    assert.match(prog1.out, /API schema v2 frozen/);

    // 5) Valid --review PASS --review-ref + --broadcast succeeds, persists t.review, and delivers broadcast to next worker!
    const okDone = await ctl([
      "done", ...revBase, "--agent", "w1", "--task", "1",
      "--review", "PASS",
      "--review-ref", "harness-session-99ab12",
      "--broadcast", "Exported helper buildX() in src/x.js for #2",
      "--summary", "Done and reviewed",
    ]);
    assert.equal(okDone.code, 0);
    assert.match(okDone.out, /\[SWARM_DONE\] #1 \[review:PASS ref=harness-session-99ab12\] \[broadcast:#2\]/);

    const claim2 = await ctl(["claim", ...revBase, "--agent", "w2"]);
    assert.equal(claim2.code, 0);
    assert.match(claim2.out, /Exported helper buildX\(\) in src\/x\.js for #2/);

    // 6) Checkpoint handoff (`--status todo`) auto-posts a handoff message into Conversations
    const handoff2 = await ctl(["done", ...revBase, "--agent", "w2", "--task", "2", "--status", "todo", "--summary", "Half done, remaining unit test"]);
    assert.equal(handoff2.code, 0);
    assert.match(handoff2.out, /\[broadcast:#3\]/);
    const claim2b = await ctl(["claim", ...revBase, "--agent", "w3"]);
    assert.equal(claim2b.code, 0);
    assert.match(claim2b.out, /\[接力 #2\] Half done, remaining unit test/);

    // 7) Dashboard HTML has #requireReviewBtn (and NO #launchRole dropdown), and POST /api/board/require-review toggles policy
    const srvInfo2 = await createDashboardServer({
      port: 0,
      enableWatcher: false,
      enableSupervisor: false,
    });
    try {
      await new Promise((r) => srvInfo2.server.listen(0, "127.0.0.1", r));
      const addr = srvInfo2.server.address();
      const baseUrl = `http://127.0.0.1:${addr.port}`;
      const html = await (await fetch(baseUrl + "/")).text();
      assert.match(html, /id="requireReviewBtn"/, "Dashboard must expose Require Review toggle");
      assert.match(html, /id="isolationModeBtn"/, "Dashboard must expose Worktree Isolation toggle");
      assert.ok(!html.includes('id="launchRole"'), "Obsolete Worker/Reviewer role dropdown must be removed");
      const csrf = html.match(/const CSRF = "([^"]+)"/)?.[1];
      assert.ok(csrf);

      // Explicitly disable requireReview via Dashboard endpoint
      const toggleOff = await (await fetch(baseUrl + "/api/board/require-review", {
        method: "POST",
        headers: { "content-type": "application/json", "origin": baseUrl, "x-swarm-token": csrf },
        body: JSON.stringify({ swarm: "review-gate-demo", project: proj, enabled: false }),
      })).json();
      assert.equal(toggleOff.ok, true);
      assert.equal(toggleOff.requireReview, false);
      assert.equal(toggleOff.requireReviewSource, "explicit");

      // Now w3 can close #2 without --review because explicit toggle overrides notes
      const doneNoRev = await ctl(["done", ...revBase, "--agent", "w3", "--task", "2", "--summary", "finished without gate"]);
      assert.equal(doneNoRev.code, 0);

      // Re-enable via Dashboard endpoint and confirm /api exposes requireReview + task #1 review record
      const toggleOn = await (await fetch(baseUrl + "/api/board/require-review", {
        method: "POST",
        headers: { "content-type": "application/json", "origin": baseUrl, "x-swarm-token": csrf },
        body: JSON.stringify({ swarm: "review-gate-demo", project: proj, enabled: true }),
      })).json();
      assert.equal(toggleOn.requireReview, true);

      const apiSnap = await (await fetch(`${baseUrl}/api?swarm=review-gate-demo&project=${encodeURIComponent(proj)}`)).json();
      assert.equal(apiSnap.requireReview, true);
      assert.equal(apiSnap.tasks.find((t) => t.id === 1).review?.verdict, "PASS");
      assert.equal(apiSnap.tasks.find((t) => t.id === 1).review?.ref, "harness-session-99ab12");

      // 8) Git repo shared -> worktree switch guard returns 409 MAIN_TREE_DIRTY until committed (or force:true)
      const gitProj = path.join(tmp, "git-switch-guard");
      fs.mkdirSync(gitProj, { recursive: true });
      execFileSync("git", ["-C", gitProj, "init", "-q"]);
      execFileSync("git", ["-C", gitProj, "config", "user.name", "Test"]);
      execFileSync("git", ["-C", gitProj, "config", "user.email", "test@example.com"]);
      fs.writeFileSync(path.join(gitProj, "init.txt"), "v1\n");
      execFileSync("git", ["-C", gitProj, "add", "-A"]);
      execFileSync("git", ["-C", gitProj, "commit", "-qm", "init"]);

      await ctl(["join", "--project", gitProj, "--swarm", "switch-guard", "--agent", "mgr", "--role", "manager", "--isolation", "shared"]);
      fs.writeFileSync(path.join(gitProj, "uncommitted.py"), "dirty = True\n");

      const dirtyRes = await fetch(`${baseUrl}/api/board/isolation`, {
        method: "POST",
        headers: { "content-type": "application/json", "origin": baseUrl, "x-swarm-token": csrf },
        body: JSON.stringify({ swarm: "switch-guard", project: gitProj, mode: "worktree" }),
      });
      assert.equal(dirtyRes.status, 409, "dirty shared->worktree switch must fail closed with HTTP 409");
      const dirtyBody = await dirtyRes.json();
      assert.equal(dirtyBody.ok, false);
      assert.equal(dirtyBody.code, "MAIN_TREE_DIRTY");
      assert.ok(dirtyBody.dirtyFiles.includes("uncommitted.py"));

      // After committing in main repo, switching to worktree succeeds cleanly (HTTP 200)
      execFileSync("git", ["-C", gitProj, "add", "-A"]);
      execFileSync("git", ["-C", gitProj, "commit", "-qm", "commit uncommitted.py"]);
      const cleanRes = await fetch(`${baseUrl}/api/board/isolation`, {
        method: "POST",
        headers: { "content-type": "application/json", "origin": baseUrl, "x-swarm-token": csrf },
        body: JSON.stringify({ swarm: "switch-guard", project: gitProj, mode: "worktree" }),
      });
      assert.equal(cleanRes.status, 200);
      assert.equal((await cleanRes.json()).isolationMode, "worktree");
    } finally {
      srvInfo2.server.close();
    }
  }

  // ---- Multi-Gemini instance detection, per-board binding, /api/launch targeting & Supervisor routing ----
  {
    const multiLaunchCalls = [];
    let currentInstances = [
      { pid: 48379, bundleId: "com.google.GeminiMacOS", bundlePath: "/Applications/Gemini.app", appName: "Gemini.app", localizedName: "Gemini", frontmost: false, openTitle: "Kortex" },
      { pid: 30835, bundleId: "com.custom.gemini.second", bundlePath: "/Applications/Gemini-2.app", appName: "Gemini-2.app", localizedName: "Gemini", frontmost: true, openTitle: "Wavec" },
    ];
    const srvInfo3 = await createDashboardServer({
      port: 0,
      enableWatcher: false,
      enableSupervisor: false,
      detectGeminiInstancesFn: async () => currentInstances,
      launchFn: async (opts) => {
        multiLaunchCalls.push(opts);
        return {
          ok: true,
          code: "OK",
          message: "Launched on selected Gemini",
          geminiPid: opts.targetPid || 48379,
          geminiAppName: opts.targetPid === 30835 ? "Gemini-2.app" : "Gemini.app",
          returnedToPreviousChat: true,
          results: opts.workers.map((w) => ({
            name: w.name,
            status: "launched",
            taskModeConfirmed: true,
            connectedFolderDetected: true,
            pasted: true,
            submitted: true,
          })),
        };
      },
    });
    await new Promise((r) => srvInfo3.server.listen(0, "127.0.0.1", r));
    const addr = srvInfo3.server.address();
    const baseUrl = `http://127.0.0.1:${addr.port}`;
    try {
      await ctl(["join", "--project", proj, "--swarm", "multi-gemini-board", "--agent", "mgr", "--role", "manager", "--goal", "Multi-Gemini routing"]);
      await ctl(["create", "--project", proj, "--swarm", "multi-gemini-board", "--agent", "mgr", "--title", "Task on Gemini-2"]);

      const listRes = await (await fetch(`${baseUrl}/api/gemini-instances?swarm=multi-gemini-board&project=${encodeURIComponent(proj)}`)).json();
      assert.equal(listRes.ok, true);
      assert.equal(listRes.instances.length, 2);
      assert.equal(listRes.savedTarget, null);

      const bindRes = await fetch(`${baseUrl}/api/board/target-gemini`, {
        method: "POST",
        headers: { "content-type": "application/json", origin: baseUrl, "x-swarm-token": srvInfo3.csrfToken },
        body: JSON.stringify({
          swarm: "multi-gemini-board",
          project: proj,
          targetGemini: currentInstances[1],
        }),
      });
      assert.equal(bindRes.status, 200);
      const bindJson = await bindRes.json();
      assert.equal(bindJson.targetGemini.pid, 30835);
      assert.equal(bindJson.resolved.targetAppPath, "/Applications/Gemini-2.app");

      const launchRes = await fetch(`${baseUrl}/api/launch`, {
        method: "POST",
        headers: { "content-type": "application/json", origin: baseUrl, "x-swarm-token": srvInfo3.csrfToken },
        body: JSON.stringify({ swarm: "multi-gemini-board", project: proj, role: "worker", count: 1 }),
      });
      assert.equal(launchRes.status, 200);
      const launchJson = await launchRes.json();
      assert.equal(launchJson.geminiPid, 30835);
      assert.equal(multiLaunchCalls.length, 1);
      assert.equal(multiLaunchCalls[0].targetPid, 30835);
      assert.equal(multiLaunchCalls[0].targetAppPath, "/Applications/Gemini-2.app");

      // Verify Supervisor routes /sidebar and resolveBoardBridgeContext to PID 30835
      srvInfo3.supervisor.lastLiveGeminiInstances = currentInstances;
      const opsSaved = srvInfo3.supervisor.store.readBoardOps(proj, "multi-gemini-board");
      const sbByPid = new Map([
        [48379, { entries: [{ id: "c_g1", title: "Wrong Gemini 1", is_in_progress: true }], partial: false }],
        [30835, { entries: [{ id: "c_g2", title: "Gemini-2 Worker", is_in_progress: true }], partial: false }],
      ]);
      const ctx30835 = srvInfo3.supervisor.resolveBoardBridgeContext(opsSaved, [], sbByPid);
      assert.equal(ctx30835.targetPid, 30835);
      assert.equal(ctx30835.sidebarEntries[0].id, "c_g2");

      // Fail-closed: if Gemini-2.app closes, /api/launch refuses to launch into Gemini.app!
      currentInstances = [currentInstances[0]];
      const missingLaunch = await fetch(`${baseUrl}/api/launch`, {
        method: "POST",
        headers: { "content-type": "application/json", origin: baseUrl, "x-swarm-token": srvInfo3.csrfToken },
        body: JSON.stringify({ swarm: "multi-gemini-board", project: proj, role: "worker", count: 1 }),
      });
      assert.equal(missingLaunch.status, 422);
      const missingJson = await missingLaunch.json();
      assert.equal(missingJson.code, "TARGET_GEMINI_NOT_RUNNING");
      assert.equal(multiLaunchCalls.length, 1, "must fail-closed instead of launching on wrong Gemini");
    } finally {
      srvInfo3.server.close();
    }
  }

  // 16. Anti-duplicate-claim ownership & returnStalledTasks guards
  {
    const { returnStalledTasks } = await import("../src/board.js");
    const { openBoard } = await import("../src/store.js");
    const guardProj = path.join(tmp, "proj-ownership-guard");
    fs.mkdirSync(guardProj, { recursive: true });
    const guardBase = ["--project", guardProj, "--swarm", "own-guard"];

    await ctl(["join", ...guardBase, "--agent", "mgr", "--role", "manager", "--goal", "Prevent duplicate claims"]);
    await ctl(["create", ...guardBase, "--agent", "mgr", "--title", "Long task 1"]);
    await ctl(["create", ...guardBase, "--agent", "mgr", "--title", "Unclaimed task 2"]);

    assert.equal((await ctl(["claim", ...guardBase, "--agent", "w1"])).code, 0);
    assert.equal((await ctl(["done", ...guardBase, "--agent", "w1", "--task", "1", "--status", "todo", "--summary", "handoff"])).code, 0);
    assert.equal((await ctl(["claim", ...guardBase, "--agent", "w2", "--task", "1"])).code, 0);

    const hijackTodo = await ctl(["done", ...guardBase, "--agent", "w1", "--task", "1", "--status", "todo", "--summary", "late overwrite"]);
    assert.equal(hijackTodo.code, 1, "former owner MUST NOT reset new owner's in_progress task to todo");
    assert.match(hijackTodo.out, /SWARM_NOT_ASSIGNEE/);

    const hijackDone = await ctl(["done", ...guardBase, "--agent", "w1", "--task", "1", "--status", "done", "--summary", "late done"]);
    assert.equal(hijackDone.code, 1, "former owner MUST NOT mark new owner's task done");
    assert.match(hijackDone.out, /SWARM_NOT_ASSIGNEE/);

    const hijackProg = await ctl(["progress", ...guardBase, "--agent", "w1", "--task", "1", "--pct", "99"]);
    assert.equal(hijackProg.code, 1, "former owner MUST NOT update progress on another owner's task");
    assert.match(hijackProg.out, /SWARM_NOT_ASSIGNEE/);

    const hijackLock = await ctl(["lock", ...guardBase, "--agent", "w1", "--task", "1", "src/shared.js"]);
    assert.equal(hijackLock.code, 1, "former owner MUST NOT acquire lock under another owner's task");
    assert.match(hijackLock.out, /SWARM_NOT_ASSIGNEE/);

    const unclaimedWorkerDone = await ctl(["done", ...guardBase, "--agent", "w1", "--task", "2", "--status", "done", "--summary", "skip claim"]);
    assert.equal(unclaimedWorkerDone.code, 1, "worker MUST NOT close unclaimed todo task without claiming it");
    assert.match(unclaimedWorkerDone.out, /SWARM_NOT_ASSIGNEE/);

    const mgrCancel = await ctl(["done", ...guardBase, "--agent", "mgr", "--task", "2", "--status", "cancelled", "--summary", "dropped"]);
    assert.equal(mgrCancel.code, 0, "manager MUST still be allowed to cancel any task");

    // Verify w2 still holds #1 cleanly
    const ownStore = await openBoard("own-guard", guardProj);
    const stAfterHijack = await ownStore.view();
    assert.equal(stAfterHijack.tasks.find((t) => t.id === 1)?.status, "in_progress");
    assert.equal(stAfterHijack.tasks.find((t) => t.id === 1)?.assignee, "w2");

    // Simulate w2 silent for 120m + offline status, and a blocked task #3
    const ago120 = new Date(Date.now() - 120 * 60_000).toISOString();
    const ago1 = new Date(Date.now() - 60_000).toISOString();
    await ownStore.update((st) => {
      st.agents.w2.lastSeen = ago120;
      st.agents.w2.status = "offline";
      st.agents.w3 = { name: "w3", role: "worker", client: "swarmctl", status: "offline", joinedAt: ago120, lastSeen: ago1 };
      st.tasks.push({ id: 3, title: "Blocked external", status: "blocked", assignee: "w3", dependsOn: [], notes: [], createdAt: ago120, updatedAt: ago1 });
    });

    // Normal `swarmctl claim` without --reclaim-stale MUST NOT steal w2's in_progress task or w3's blocked task!
    const clIdle = await ctl(["claim", ...guardBase, "--agent", "w4"]);
    assert.equal(clIdle.code, 0);
    assert.match(clIdle.out, /SWARM_IDLE/);

    // Direct returnStalledTasks must NEVER return blocked tasks or offline in_progress tasks under CLI_REASSIGN_MS (180m)
    const stDirect = await ownStore.view();
    const movedShort = returnStalledTasks(stDirect);
    assert.equal(movedShort.length, 0, "blocked and <180m offline cli in_progress tasks must NOT be reclaimed");

    // Verify reserved task prompt targets --task <id> and includes SWARM_NOT_ASSIGNEE / SWARM_STALE_CLAIM / --claim-token rules
    const reservedPrompt = buildWorkerLaunchPrompt({ name: "own-guard-w5", role: "worker", project: guardProj, swarm: "own-guard", mode: "cli", taskId: 7 });
    assert.match(reservedPrompt, /swarmctl claim.*--task 7/);
    assert.match(reservedPrompt, /SWARM_NOT_ASSIGNEE/);
    assert.match(reservedPrompt, /SWARM_STALE_CLAIM/);
    assert.match(reservedPrompt, /--claim-token/);

    // 18. Regression (T19 exact reproduction): Claim lease tokens prevent same-agent zombie hijacking & dual-window claim reentry!
    const leaseProj = path.join(tmp, "proj-claim-lease");
    fs.mkdirSync(leaseProj, { recursive: true });
    const leaseBase = ["--project", leaseProj, "--swarm", "lease-guard"];
    assert.equal((await rawCtl(["join", ...leaseBase, "--agent", "mgr", "--role", "manager", "--goal", "Lease test"])).code, 0);
    assert.equal((await rawCtl(["create", ...leaseBase, "--agent", "mgr", "--title", "Task 19 Repro"])).code, 0);

    // Window A claims #1 as w2 -> gets tok1 (epoch=1)
    const cA = await rawCtl(["claim", ...leaseBase, "--agent", "w2", "--json"]);
    assert.equal(cA.code, 0);
    const jA = JSON.parse(cA.out);
    assert.ok(jA.claimToken && jA.claimToken.length >= 6, "claim must issue a non-empty claimToken");
    assert.equal(jA.claimEpoch, 1);

    // Anti-reentry: Window B accidentally calling `claim` with the SAME active --agent w2 WITHOUT tok1 MUST be rejected with [SWARM_AGENT_BUSY] (exit 1)!
    const dupClaim = await rawCtl(["claim", ...leaseBase, "--agent", "w2"]);
    assert.equal(dupClaim.code, 1, "second window reusing active --agent w2 must fail with exit 1");
    assert.match(dupClaim.out, /\[SWARM_AGENT_BUSY\]/);
    assert.doesNotMatch(dupClaim.out, /WorktreePath|ClaimToken\s*:/, "rejected busy claim must not leak WorktreePath or ClaimToken");

    // Same window resuming WITH matching --claim-token succeeds (ALREADY_IN_PROGRESS)
    const resumeA = await rawCtl(["claim", ...leaseBase, "--agent", "w2", "--claim-token", jA.claimToken]);
    assert.equal(resumeA.code, 0);
    assert.match(resumeA.out, /\[SWARM_ALREADY_IN_PROGRESS\]/);

    // Window A marks #1 blocked using tok1 (retiring tok1)
    assert.equal((await rawCtl(["done", ...leaseBase, "--agent", "w2", "--task", "1", "--claim-token", jA.claimToken, "--status", "blocked", "--summary", "R3 fail"])).code, 0);

    // Window B manually reuses --agent w2 to reopen #1 and re-claim -> gets tok2 (epoch=2)
    assert.equal((await rawCtl(["done", ...leaseBase, "--agent", "w2", "--task", "1", "--status", "todo", "--summary", "reopen"])).code, 0);
    const cB = await rawCtl(["claim", ...leaseBase, "--agent", "w2", "--json"]);
    assert.equal(cB.code, 0);
    const jB = JSON.parse(cB.out);
    assert.equal(jB.claimEpoch, 2);
    assert.notEqual(jB.claimToken, jA.claimToken, "new claim must mint a brand-new claimToken");
    assert.equal((await rawCtl(["lock", ...leaseBase, "--agent", "w2", "--task", "1", "--claim-token", jB.claimToken, "src/t19.rs"])).code, 0);

    // Zombie Window A wakes up and tries to reset #1 to todo or unlock or lock with NO token or STALE tok1 -> ALL MUST BE REJECTED!
    const zombNoTok = await rawCtl(["done", ...leaseBase, "--agent", "w2", "--task", "1", "--status", "todo", "--summary", "zombie handoff"]);
    assert.equal(zombNoTok.code, 1, "missing claim-token must be rejected");
    assert.match(zombNoTok.out, /\[SWARM_CLAIM_TOKEN_REQUIRED\]/);

    const zombOldTok = await rawCtl(["done", ...leaseBase, "--agent", "w2", "--task", "1", "--claim-token", jA.claimToken, "--status", "todo", "--summary", "zombie stale tok"]);
    assert.equal(zombOldTok.code, 1, "stale claim-token from epoch 1 must be rejected");
    assert.match(zombOldTok.out, /\[SWARM_STALE_CLAIM\]/);

    const zombUnlock = await rawCtl(["unlock", ...leaseBase, "--agent", "w2", "--claim-token", jA.claimToken]);
    assert.equal(zombUnlock.code, 1, "zombie window must not unlock live window's files");
    assert.match(zombUnlock.out, /\[SWARM_STALE_CLAIM\]/);

    const zombLock = await rawCtl(["lock", ...leaseBase, "--agent", "w2", "--task", "1", "src/extra.rs"]);
    assert.equal(zombLock.code, 1, "lock without claim-token must be rejected");
    assert.match(zombLock.out, /\[SWARM_CLAIM_TOKEN_REQUIRED\]/);

    // Verify Window B still holds #1 in_progress + lock intact, and completes cleanly with tok2
    const leaseStore = await openBoard("lease-guard", leaseProj);
    const stMid = await leaseStore.view();
    assert.equal(stMid.tasks[0].status, "in_progress");
    assert.equal(stMid.locks["src/t19.rs"]?.by, "w2");
    const doneB = await rawCtl(["done", ...leaseBase, "--agent", "w2", "--task", "1", "--claim-token", jB.claimToken, "--summary", "Window B cleanly finished"]);
    assert.equal(doneB.code, 0);
    assert.match(doneB.out, /ONE_TASK_DONE -> STOP THIS TURN IMMEDIATELY/);

    // 19. Regression: One-Window-One-Task Iron Law (SWARM_ONE_TASK_LIMIT), blocked --takeover, and slim Shared Board Notes
    const ironProj = path.join(tmp, "proj-iron-law");
    fs.mkdirSync(ironProj, { recursive: true });
    const ironBase = ["--project", ironProj, "--swarm", "iron-law"];
    assert.equal((await rawCtl(["join", ...ironBase, "--agent", "mgr", "--role", "manager", "--goal", "One task + takeover"])).code, 0);
    assert.equal((await rawCtl(["create", ...ironBase, "--agent", "mgr", "--title", "[W1][coder][T01] Task One"])).code, 0);
    assert.equal((await rawCtl(["create", ...ironBase, "--agent", "mgr", "--title", "[W1][coder][T02] Task Two"])).code, 0);
    assert.equal((await rawCtl(["create", ...ironBase, "--agent", "mgr", "--title", "[W1][coder][T03] Blocked Takeover Target"])).code, 0);
    // Add a short note (printed inline) and a huge multi-line note (must print pointer only to avoid POLICY_DECISION_DENY)
    assert.equal((await rawCtl(["note-set", ...ironBase, "--agent", "mgr", "--key", "short_hint", "--value", "keep it short"])).code, 0);
    const hugeNote = "RULE LINE 1\n" + "DO NOT DUMP THIS INTO STDOUT ".repeat(30);
    assert.equal((await rawCtl(["note-set", ...ironBase, "--agent", "mgr", "--key", "global_review_command", "--value", hugeNote])).code, 0);

    // w1 claims #1 -> stdout shows short_hint inline, pointer-summarizes huge note
    const c1 = await rawCtl(["claim", ...ironBase, "--agent", "w1"]);
    assert.equal(c1.code, 0);
    assert.match(c1.out, /short_hint: keep it short/);
    assert.match(c1.out, /global_review_command: \(.*swarmctl note-get --key global_review_command/);
    assert.doesNotMatch(c1.out, /DO NOT DUMP THIS INTO STDOUT/, "long shared notes must NOT flood claim stdout");
    const c1Tok = c1.out.match(/ClaimToken\s*:\s*([a-zA-Z0-9_-]+)/)?.[1];
    assert.ok(c1Tok);

    // w1 finishes #1 -> done hint forbids second claim
    const d1 = await rawCtl(["done", ...ironBase, "--agent", "w1", "--task", "1", "--claim-token", c1Tok, "--summary", "done #1"]);
    assert.equal(d1.code, 0);
    assert.match(d1.out, /NEXT_RUNNABLE=2 \| ONE_TASK_DONE -> STOP THIS TURN IMMEDIATELY/);

    // w1 tries to claim #2 in same window -> MUST BE REJECTED with [SWARM_ONE_TASK_LIMIT] (exit 1)
    const c1Second = await rawCtl(["claim", ...ironBase, "--agent", "w1"]);
    assert.equal(c1Second.code, 1, "worker must be blocked from claiming a 2nd task in the same window");
    assert.match(c1Second.out, /\[SWARM_ONE_TASK_LIMIT\]/);

    // Explicit --allow-multi escape hatch works if operator overrides
    const c1Multi = await rawCtl(["claim", ...ironBase, "--agent", "w1", "--allow-multi", "--json"]);
    assert.equal(c1Multi.code, 0);
    const jMulti = JSON.parse(c1Multi.out);
    assert.equal(jMulti.task.id, 2);

    // w2 claims #3, locks a file, then marks #3 blocked
    const c3 = await rawCtl(["claim", ...ironBase, "--agent", "w2", "--task", "3", "--json"]);
    assert.equal(c3.code, 0);
    const j3 = JSON.parse(c3.out);
    assert.equal((await rawCtl(["lock", ...ironBase, "--agent", "w2", "--task", "3", "--claim-token", j3.claimToken, "src/t3.rs"])).code, 0);
    assert.equal((await rawCtl(["done", ...ironBase, "--agent", "w2", "--task", "3", "--claim-token", j3.claimToken, "--status", "blocked", "--summary", "window poisoned"])).code, 0);

    // w3 tries to claim blocked #3 WITHOUT --takeover -> rejected with clear guidance
    await assert.rejects(
      () => rawCtl(["claim", ...ironBase, "--agent", "w3", "--task", "3"]),
      /--takeover/,
    );

    // w3 claims blocked #3 WITH --takeover -> atomic takeover succeeds, bumps epoch, releases old lock, records history!
    const c3Takeover = await rawCtl(["claim", ...ironBase, "--agent", "w3", "--task", "3", "--takeover", "--json"]);
    assert.equal(c3Takeover.code, 0);
    const j3Take = JSON.parse(c3Takeover.out);
    assert.equal(j3Take.task.id, 3);
    assert.equal(j3Take.task.assignee, "w3");
    assert.equal(j3Take.claimEpoch, 2);
    assert.notEqual(j3Take.claimToken, j3.claimToken);
    const ironStore = await openBoard("iron-law", ironProj);
    const stIron = await ironStore.view();
    assert.equal(stIron.locks["src/t3.rs"], undefined, "takeover must release previous agent's locks on the task");
    const t3 = stIron.tasks.find((t) => t.id === 3);
    assert.equal(t3?.handover?.from, "w2");
    assert.equal(t3?.claimHistory?.at(-1)?.takeoverFrom, "w2");
  }

  console.log("swarmctl & dashboard launch tests passed");
} finally {
  if (prevHome === undefined) delete process.env.SWARM_MCP_HOME;
  else process.env.SWARM_MCP_HOME = prevHome;
  fs.rmSync(tmp, { recursive: true, force: true });
}
