// Live dashboard: a page on the user's own computer showing everything the swarm is doing.
//
//   swarm-mcp dashboard [--swarm name] [--project folder] [--no-open]
//
// Always on http://127.0.0.1:56432 (SWARM_DASHBOARD_PORT to change), so the address never moves.
// One dashboard serves every board: the board is picked in the page or by ?swarm=&project= in the URL.
// The manager gets the link when it joins; any agent can hand it out with swarm_dashboard.

import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import { SwarmStore, followMove, listProjects, listSwarms, pushEvent, registerProjectDir, swarmHome } from "./store.js";
import { HEARTBEAT_MS, isReviewRequired, isWorktreeIsolation, isolationPolicy, reviewPolicy } from "./board.js";
import {
  HARD_MAX_WORKERS,
  buildManagerPrompt,
  buildWorkerLaunchPrompt,
  detectRunningGeminiInstances,
  launchDesktopWorkers,
  launchManagerCloseoutWindow,
  normalizeTargetGemini,
  probeDesktopLauncher,
  remediationForCode,
  resolveTargetGeminiSpec,
} from "./launcher.js";
import {
  SwarmSupervisor,
  buildHandoverFocusBrief,
  getKnownWorkers,
  isCheckpointHandoverTask,
  nextFreshWorkerName,
} from "./supervisor.js";
import {
  pickNextWorkerNames,
  readRecentReservations,
  recordRecentReservations,
} from "./launch_cli.js";
import { countWaveRunnable } from "./swarmctl.js";
import { checkWorktreeSwitchSafety } from "./worktree.js";

export const DASHBOARD_PORT = Number(process.env.SWARM_DASHBOARD_PORT) || 56432;
const ENTRY = path.join(path.dirname(fileURLToPath(import.meta.url)), "index.js");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export function dashboardUrl(swarm = "default", project = null) {
  const q = new URLSearchParams();
  if (swarm && swarm !== "default") q.set("swarm", swarm);
  if (project) q.set("project", project);
  return `http://127.0.0.1:${DASHBOARD_PORT}/${q.size ? `?${q}` : ""}`;
}

export function openBrowser(url) {
  const [cmd, args] =
    process.platform === "win32" ? ["cmd", ["/c", "start", "", url]] : process.platform === "darwin" ? ["open", [url]] : ["xdg-open", [url]];
  try {
    spawn(cmd, args, { detached: true, stdio: "ignore", windowsHide: true }).unref();
  } catch {
    // no browser to open; the address is printed anyway
  }
}

async function alive() {
  try {
    const r = await fetch(`http://127.0.0.1:${DASHBOARD_PORT}/api/health`, { signal: AbortSignal.timeout(1000) });
    return r.ok && (await r.json()).swarm === true;
  } catch {
    return false;
  }
}

const readJson = (file) => {
  try {
    return JSON.parse(fs.readFileSync(file, "utf8"));
  } catch {
    return null;
  }
};

const BOARD_JSON_CACHE = new Map();

function readBoardJsonCached(file) {
  let mtimeMs = 0;
  try {
    mtimeMs = fs.statSync(file).mtimeMs;
  } catch {
    BOARD_JSON_CACHE.delete(file);
    return null;
  }
  const hit = BOARD_JSON_CACHE.get(file);
  if (hit && hit.mtimeMs === mtimeMs) return hit.data;
  const data = readJson(file);
  if (BOARD_JSON_CACHE.size > 256) BOARD_JSON_CACHE.clear();
  BOARD_JSON_CACHE.set(file, { mtimeMs, data });
  return data;
}

function readBoardProgress(project, swarm, supervisor = null) {
  const file = project
    ? path.join(project, ".swarm", `${swarm}.json`)
    : path.join(swarmHome(), `${swarm}.json`);
  const data = readBoardJsonCached(file);
  if (!data || !Array.isArray(data.tasks)) {
    return { done: 0, total: 0, percent: 0, inProgress: 0, activeRunning: 0, stalledInProgress: 0, finished: false };
  }
  const live = data.tasks.filter((t) => t.status !== "cancelled");
  const done = live.filter((t) => t.status === "done").length;
  const inProgTasks = live.filter((t) => t.status === "in_progress");
  const nowMs = Date.now();
  let activeRunning = 0;
  let stalledInProgress = 0;
  let liveSource = "board";
  if (supervisor && typeof supervisor.getBoardRuntimeStatus === "function") {
    const rt = supervisor.getBoardRuntimeStatus(project, swarm, data, nowMs);
    activeRunning = rt.activeRunning;
    stalledInProgress = rt.stalledInProgress;
    liveSource = rt.liveSource || "board";
  } else {
    const agents = data.agents && typeof data.agents === "object" ? data.agents : {};
    activeRunning = inProgTasks.filter((t) => {
      const a = t?.assignee ? agents[t.assignee] : null;
      const cands = [t.progressAt, t.updatedAt, t.claimedAt, a?.lastSeen]
        .map((v) => Date.parse(v || ""))
        .filter((n) => Number.isFinite(n) && n > 0);
      const ts = cands.length ? Math.max(...cands) : 0;
      return ts > 0 && nowMs - ts < 15 * 60_000;
    }).length;
    stalledInProgress = Math.max(0, inProgTasks.length - activeRunning);
  }
  const total = live.length;
  const percent = total ? Math.round((done / total) * 100) : 0;
  const unstarted = total > 0 && !data.finishedAt && getKnownWorkers(data).size === 0;
  return { done, total, percent, inProgress: inProgTasks.length, activeRunning, stalledInProgress, unstarted, liveSource, finished: Boolean(data.finishedAt) };
}

function formatBoardOptionLabel(baseLabel, prog) {
  if (!prog || prog.total === 0) return `[—] ${baseLabel}`;
  let badge = `${prog.percent}%`;
  if (prog.finished) {
    badge = `${prog.percent}% ✓`;
  } else if (prog.activeRunning > 0 && prog.stalledInProgress > 0) {
    badge = `${prog.percent}% · ${prog.activeRunning}跑/${prog.stalledInProgress}停`;
  } else if (prog.activeRunning > 0) {
    badge = `${prog.percent}% · ${prog.activeRunning}跑`;
  } else if (prog.stalledInProgress > 0) {
    badge = `${prog.percent}% · ${prog.stalledInProgress}停`;
  } else if (prog.unstarted) {
    badge = `${prog.percent}% · 待启动（0 Worker）`;
  }
  return `[${badge}] ${baseLabel} (${prog.done}/${prog.total})`;
}

export function sortBoardsAsc(list) {
  return [...list].sort((a, b) => {
    // Keep empty placeholder boards (e.g. [—] default (global)) at the bottom
    const aEmpty = !a || a.total === 0 ? 1 : 0;
    const bEmpty = !b || b.total === 0 ? 1 : 0;
    if (aEmpty !== bEmpty) return aEmpty - bEmpty;
    // Primary: completion percentage ascending (0% -> 100%)
    const pctDiff = (a.percent ?? 0) - (b.percent ?? 0);
    if (pctDiff !== 0) return pctDiff;
    // Same percentage: unfinished before finished ([100%] before [100% ✓])
    const finDiff = Number(Boolean(a.finished)) - Number(Boolean(b.finished));
    if (finDiff !== 0) return finDiff;
    // Within same tier (e.g. 0%), actively running boards first
    const runDiff = (b.activeRunning ?? 0) - (a.activeRunning ?? 0);
    if (runDiff !== 0) return runDiff;
    const progDiff = (b.inProgress ?? 0) - (a.inProgress ?? 0);
    if (progDiff !== 0) return progDiff;
    // Deterministic stable tie-breakers (no jitter on heartbeat updates)
    const doneDiff = (a.done ?? 0) - (b.done ?? 0);
    if (doneDiff !== 0) return doneDiff;
    return String(a.baseLabel || a.swarm || "").localeCompare(String(b.baseLabel || b.swarm || ""), "zh-Hans-CN");
  });
}

function boards(supervisor = null) {
  const global = listSwarms().map((swarm) => {
    const baseLabel = `${swarm} (global)`;
    const prog = readBoardProgress(null, swarm, supervisor);
    return { swarm, project: null, ...prog, baseLabel, label: formatBoardOptionLabel(baseLabel, prog) };
  });
  const projects = listProjects().map((p) => {
    const baseLabel = `${path.basename(p.root)}${p.swarm === "default" ? "" : ` / ${p.swarm}`}`;
    const prog = readBoardProgress(p.root, p.swarm, supervisor);
    return { swarm: p.swarm, project: p.root, usedAt: p.usedAt, ...prog, baseLabel, label: formatBoardOptionLabel(baseLabel, prog) };
  });
  return sortBoardsAsc([...projects, ...global]);
}

function sendMacNotification(title, body) {
  if (process.platform !== "darwin" || process.env.SWARM_NO_NOTIFY) return;
  try {
    spawn(
      "osascript",
      [
        "-e",
        'on run argv\ndisplay notification (item 2 of argv) with title (item 1 of argv) sound name "Glass"\nend run',
        String(title || "Swarm"),
        String(body || ""),
      ],
      { detached: true, stdio: "ignore" },
    ).unref();
  } catch {
    // notification is best-effort
  }
}

export function boardWaveSummary(state) {
  const live = (state.tasks || []).filter((t) => t.status !== "cancelled");
  const done = live.filter((t) => t.status === "done").length;
  const inProgress = live.filter((t) => t.status === "in_progress").length;
  const review = live.filter((t) => t.status === "review").length;
  const blocked = live.filter((t) => t.status === "blocked").length;
  const runnable = countWaveRunnable(state);
  const waitingDeps = live.filter((t) => t.status === "todo").length - runnable;
  return {
    total: live.length,
    done,
    inProgress,
    review,
    blocked,
    runnable,
    waitingDeps: Math.max(0, waitingDeps),
    suggestedCount: Math.min(4, Math.max(0, runnable)),
  };
}

/** Pure transition check: returns { key, title, body } when a user-actionable wave milestone occurs, else null. */
export function evaluateWaveNotification(boardLabel, prev, cur) {
  if (!prev || !cur || cur.total === 0) return null;
  if (cur.done === cur.total && prev.done < cur.total) {
    return {
      key: `all_done:${cur.done}/${cur.total}`,
      title: `Swarm · ${boardLabel} 全部完成`,
      body: `共 ${cur.done}/${cur.total} 项任务已 done，可前往看板验收收尾。`,
    };
  }
  if (prev.inProgress > 0 && cur.inProgress === 0 && cur.runnable > 0) {
    return {
      key: `wave_ready:${cur.done}:${cur.runnable}`,
      title: `Swarm · ${boardLabel} 当前波次已完成`,
      body: `已解锁 ${cur.runnable} 个待执行任务，打开 Dashboard 一键启动下一波。`,
    };
  }
  if (cur.review > prev.review && cur.inProgress === 0) {
    return {
      key: `review_ready:${cur.review}`,
      title: `Swarm · ${boardLabel} 待 Review`,
      body: `有 ${cur.review} 项任务进入 review 状态等待复核。`,
    };
  }
  if (cur.blocked > prev.blocked) {
    return {
      key: `blocked:${cur.blocked}`,
      title: `Swarm · ${boardLabel} 有任务受阻`,
      body: `当前有 ${cur.blocked} 项任务处于 blocked 状态，请查看看板详情。`,
    };
  }
  return null;
}

function isLocalHostHeader(host) {
  return /^(127\.0\.0\.1|localhost)(:\d+)?$/i.test(String(host || "").trim());
}

function isLocalOriginHeader(origin) {
  if (!origin) return true;
  return /^http:\/\/(127\.0\.0\.1|localhost)(:\d+)?$/i.test(String(origin).trim());
}

function tokensEqual(a, b) {
  const ba = Buffer.from(String(a || ""), "utf8");
  const bb = Buffer.from(String(b || ""), "utf8");
  return ba.length === bb.length && ba.length > 0 && crypto.timingSafeEqual(ba, bb);
}

function readBody(req, limitBytes = 16384) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on("data", (c) => {
      size += c.length;
      if (size > limitBytes) {
        reject(new Error("Request body too large"));
        req.destroy();
        return;
      }
      chunks.push(c);
    });
    req.on("end", () => resolve(Buffer.concat(chunks).toString("utf8")));
    req.on("error", reject);
  });
}

export async function createDashboardServer({
  launchFn = launchDesktopWorkers,
  launchManagerFn = launchManagerCloseoutWindow,
  probeFn = probeDesktopLauncher,
  detectGeminiInstancesFn = null,
  notifyFn = sendMacNotification,
  enableWatcher = !process.env.SWARM_NO_WATCHER,
  enableSupervisor = !process.env.SWARM_NO_WATCHER,
  watchIntervalMs = 3000,
  supervisorOptions = {},
} = {}) {
  const { snapshot } = await import("./server.js"); // lazy: server.js imports this module too
  const csrfToken = crypto.randomBytes(24).toString("hex");
  let launchInFlight = false;
  let notifyEnabled = true;

  const supervisor = new SwarmSupervisor({
    launchFn,
    launchManagerFn,
    notifyFn,
    isLaunchBusyFn: () => launchInFlight,
    setLaunchBusyFn: (v) => {
      launchInFlight = Boolean(v);
    },
    ...supervisorOptions,
  });

  const prevSummaries = new Map();
  const prevBoardMtimes = new Map();
  const sentNotifKeys = new Map();
  const apiWaveCache = new Map();
  let watcherTimer = null;
  let watcherInFlight = false;

  function getCachedWaveSummary(boardFile, state) {
    const rev = Number(state?.rev || 0);
    const nowMs = Date.now();
    const hit = apiWaveCache.get(boardFile);
    if (hit && hit.rev === rev && nowMs - hit.at < 3000) {
      return hit.wave;
    }
    const wave = boardWaveSummary(state);
    apiWaveCache.set(boardFile, { rev, at: nowMs, wave });
    if (apiWaveCache.size > 128) apiWaveCache.clear();
    return wave;
  }

  async function listLiveGeminiInstances() {
    if (typeof detectGeminiInstancesFn === "function") {
      const list = await detectGeminiInstancesFn();
      return Array.isArray(list) ? list : [];
    }
    let bridgeHealth = supervisor?.lastBridgeHealth || null;
    if (!bridgeHealth?.ok || !Array.isArray(bridgeHealth?.attached_instances)) {
      try {
        bridgeHealth = await supervisor.bridge.health();
      } catch {}
    }
    return detectRunningGeminiInstances({ bridgeHealth });
  }

  async function pollBoardsForNotifications() {
    if (!notifyEnabled || watcherInFlight) return;
    watcherInFlight = true;
    try {
      const rawBoards = [
        ...listProjects().map((p) => ({
          swarm: p.swarm,
          project: p.root,
          label: `${path.basename(p.root)}${p.swarm === "default" ? "" : ` / ${p.swarm}`}`,
        })),
        ...listSwarms().map((swarm) => ({ swarm, project: null, label: `${swarm} (global)` })),
      ];
      for (const b of rawBoards) {
        const bKey = `${b.project || "global"}::${b.swarm}`;
        const boardFile = b.project
          ? path.join(b.project, ".swarm", `${b.swarm}.json`)
          : path.join(swarmHome(), `${b.swarm}.json`);
        let mtimeMs = 0;
        try {
          mtimeMs = fs.statSync(boardFile).mtimeMs;
        } catch {
          continue;
        }
        // Skip unchanged boards (zero locks, zero JSON parsing, zero synchronous git spawns)
        if (prevBoardMtimes.get(bKey) === mtimeMs && prevSummaries.has(bKey)) {
          continue;
        }
        try {
          const cached = readBoardJsonCached(boardFile);
          if (cached?.finishedAt && prevSummaries.has(bKey)) {
            prevBoardMtimes.set(bKey, mtimeMs);
            continue;
          }
          const store = await followMove(new SwarmStore(b.swarm, { project: b.project || null }));
          const state = await store.view();
          const cur = boardWaveSummary(state);
          prevBoardMtimes.set(bKey, mtimeMs);
          const prev = prevSummaries.get(bKey);
          prevSummaries.set(bKey, cur);
          const ev = evaluateWaveNotification(b.label || b.swarm, prev, cur);
          if (ev && sentNotifKeys.get(bKey) !== ev.key) {
            sentNotifKeys.set(bKey, ev.key);
            notifyFn(ev.title, ev.body);
          }
        } catch {
          // ignore transient unreadable board files
        }
      }
    } finally {
      watcherInFlight = false;
    }
  }

  if (enableWatcher) {
    pollBoardsForNotifications().catch(() => {});
    watcherTimer = setInterval(() => {
      pollBoardsForNotifications().catch(() => {});
    }, watchIntervalMs);
    watcherTimer.unref();
  }
  if (enableSupervisor) {
    supervisor.start();
  }

  const server = http.createServer(async (req, res) => {
    const u = new URL(req.url, "http://127.0.0.1");
    try {
      if (!isLocalHostHeader(req.headers.host)) {
        return send(res, 403, "application/json", JSON.stringify({ error: "Forbidden host" }));
      }
      if (u.pathname === "/api/health") {
        return send(
          res,
          200,
          "application/json",
          JSON.stringify({ swarm: true, launchApi: true, supervisorApi: true, supervisorEnabled: supervisor.config.enabled, notifyEnabled }),
        );
      }
      if (u.pathname === "/api/supervisor/state") {
        return send(res, 200, "application/json", JSON.stringify(supervisor.getState()));
      }
      if (u.pathname === "/api/supervisor/toggle" && req.method === "POST") {
        if (!isLocalOriginHeader(req.headers.origin) || !tokensEqual(req.headers["x-swarm-token"], csrfToken)) {
          return send(res, 403, "application/json", JSON.stringify({ ok: false, code: "FORBIDDEN", error: "Invalid CSRF token or origin" }));
        }
        const body = JSON.parse((await readBody(req)) || "{}");
        const nextEnabled = typeof body.enabled === "boolean" ? body.enabled : !supervisor.config.enabled;
        const st = supervisor.setEnabled(nextEnabled);
        return send(res, 200, "application/json", JSON.stringify({ ok: true, state: st }));
      }
      if (u.pathname === "/api/supervisor/board-toggle" && req.method === "POST") {
        if (!isLocalOriginHeader(req.headers.origin) || !tokensEqual(req.headers["x-swarm-token"], csrfToken)) {
          return send(res, 403, "application/json", JSON.stringify({ ok: false, code: "FORBIDDEN", error: "Invalid CSRF token or origin" }));
        }
        const body = JSON.parse((await readBody(req)) || "{}");
        const sw = String(body.swarm || "default").trim() || "default";
        const proj = body.project ? String(body.project) : null;
        const nextManaged = typeof body.managed === "boolean" ? body.managed : !supervisor.isBoardManaged(proj, sw);
        const st = supervisor.setBoardManaged(proj, sw, nextManaged);
        return send(res, 200, "application/json", JSON.stringify({ ok: true, managed: nextManaged, state: st }));
      }
      if (u.pathname === "/api/supervisor/scan" && req.method === "POST") {
        if (!isLocalOriginHeader(req.headers.origin) || !tokensEqual(req.headers["x-swarm-token"], csrfToken)) {
          return send(res, 403, "application/json", JSON.stringify({ ok: false, code: "FORBIDDEN", error: "Invalid CSRF token or origin" }));
        }
        const result = await supervisor.triggerScanNow();
        return send(res, 200, "application/json", JSON.stringify({ ...result, state: supervisor.getState() }));
      }
      if (u.pathname === "/api/supervisor/wake-manager" && req.method === "POST") {
        if (!isLocalOriginHeader(req.headers.origin) || !tokensEqual(req.headers["x-swarm-token"], csrfToken)) {
          return send(res, 403, "application/json", JSON.stringify({ ok: false, code: "FORBIDDEN", error: "Invalid CSRF token or origin" }));
        }
        const body = JSON.parse((await readBody(req)) || "{}");
        const sw = String(body.swarm || "default").trim() || "default";
        const proj = body.project ? String(body.project) : null;
        const reason = body.reason ? String(body.reason) : "人类在看板点击「唤醒终验 Manager」";
        const result = await supervisor.wakeManagerForBoard(proj, sw, { force: true, customReason: reason });
        return send(res, result.ok ? 200 : 422, "application/json", JSON.stringify({ ...result, state: supervisor.getState() }));
      }
      if (u.pathname === "/api/supervisor/dismiss-card" && req.method === "POST") {
        if (!isLocalOriginHeader(req.headers.origin) || !tokensEqual(req.headers["x-swarm-token"], csrfToken)) {
          return send(res, 403, "application/json", JSON.stringify({ ok: false, code: "FORBIDDEN", error: "Invalid CSRF token or origin" }));
        }
        const body = JSON.parse((await readBody(req)) || "{}");
        const result = supervisor.dismissCard(String(body.cardId || ""));
        return send(res, 200, "application/json", JSON.stringify({ ...result, state: supervisor.getState() }));
      }
      if (u.pathname === "/api/supervisor/action" && req.method === "POST") {
        if (!isLocalOriginHeader(req.headers.origin) || !tokensEqual(req.headers["x-swarm-token"], csrfToken)) {
          return send(res, 403, "application/json", JSON.stringify({ ok: false, code: "FORBIDDEN", error: "Invalid CSRF token or origin" }));
        }
        const body = JSON.parse((await readBody(req)) || "{}");
        const result = await supervisor.executeCardAction(String(body.cardId || ""), String(body.action || ""));
        return send(res, result.ok ? 200 : 422, "application/json", JSON.stringify({ ...result, state: supervisor.getState() }));
      }
      if (u.pathname === "/api/boards") return send(res, 200, "application/json", JSON.stringify(boards(supervisor)));
      if (u.pathname === "/api/projects/add" && req.method === "POST") {
        if (!isLocalOriginHeader(req.headers.origin) || !tokensEqual(req.headers["x-swarm-token"], csrfToken)) {
          return send(res, 403, "application/json", JSON.stringify({ ok: false, code: "FORBIDDEN", error: "Invalid CSRF token or origin" }));
        }
        const body = JSON.parse((await readBody(req)) || "{}");
        const reg = registerProjectDir(body.path);
        if (!reg.ok) {
          return send(res, 400, "application/json", JSON.stringify(reg));
        }
        const all = boards(supervisor);
        const projectBoards = all.filter((b) => b.project === reg.root);
        return send(res, 200, "application/json", JSON.stringify({ ok: true, root: reg.root, boards: all, projectBoards }));
      }
      if (u.pathname === "/api/probe") {
        const probe = await probeFn();
        return send(res, 200, "application/json", JSON.stringify(probe));
      }
      if (u.pathname === "/api/notify" && req.method === "POST") {
        if (!isLocalOriginHeader(req.headers.origin) || !tokensEqual(req.headers["x-swarm-token"], csrfToken)) {
          return send(res, 403, "application/json", JSON.stringify({ ok: false, error: "Invalid CSRF token or origin" }));
        }
        const body = JSON.parse((await readBody(req)) || "{}");
        if (typeof body.enabled === "boolean") notifyEnabled = body.enabled;
        return send(res, 200, "application/json", JSON.stringify({ ok: true, notifyEnabled }));
      }
      if (u.pathname === "/api/gemini-instances") {
        const instances = await listLiveGeminiInstances();
        const sw = u.searchParams.get("swarm") ? String(u.searchParams.get("swarm")).trim() || "default" : null;
        const proj = u.searchParams.get("project") || null;
        let savedTarget = null;
        if (sw) {
          try {
            savedTarget = supervisor.store.readBoardOps(proj, sw).targetGemini || null;
          } catch {}
        }
        const resolved = resolveTargetGeminiSpec(savedTarget, instances);
        return send(
          res,
          200,
          "application/json",
          JSON.stringify({ ok: true, instances, savedTarget, resolved }),
        );
      }
      if (u.pathname === "/api/board/target-gemini" && req.method === "POST") {
        if (!isLocalOriginHeader(req.headers.origin) || !tokensEqual(req.headers["x-swarm-token"], csrfToken)) {
          return send(res, 403, "application/json", JSON.stringify({ ok: false, code: "FORBIDDEN", error: "Invalid CSRF token or origin" }));
        }
        const body = JSON.parse((await readBody(req)) || "{}");
        const targetSwarm = String(body.swarm || "default").trim() || "default";
        const targetProject = body.project ? String(body.project) : null;
        const rawTarget = body.targetGemini === "auto" ? null : normalizeTargetGemini(body.targetGemini);
        const ops = supervisor.store.readBoardOps(targetProject, targetSwarm);
        ops.targetGemini = rawTarget;
        supervisor.store.writeBoardOps(targetProject, targetSwarm, ops);
        const instances = await listLiveGeminiInstances();
        const resolved = resolveTargetGeminiSpec(ops.targetGemini, instances);
        return send(
          res,
          200,
          "application/json",
          JSON.stringify({ ok: true, targetGemini: ops.targetGemini, resolved, instances }),
        );
      }
      if (u.pathname === "/api/board/require-review" && req.method === "POST") {
        if (!isLocalOriginHeader(req.headers.origin) || !tokensEqual(req.headers["x-swarm-token"], csrfToken)) {
          return send(res, 403, "application/json", JSON.stringify({ ok: false, code: "FORBIDDEN", error: "Invalid CSRF token or origin" }));
        }
        const body = JSON.parse((await readBody(req)) || "{}");
        const targetSwarm = String(body.swarm || "default").trim() || "default";
        const targetProject = body.project ? String(body.project) : null;
        const store = await followMove(new SwarmStore(targetSwarm, { project: targetProject }));
        const policy = await store.update((state) => {
          if (body.enabled === null || body.enabled === "auto") delete state.requireReview;
          else state.requireReview = Boolean(body.enabled);
          pushEvent(
            state,
            "dashboard",
            "config",
            `dashboard set requireReview=${body.enabled === null || body.enabled === "auto" ? "auto" : String(Boolean(body.enabled))}`,
          );
          return reviewPolicy(state);
        });
        return send(
          res,
          200,
          "application/json",
          JSON.stringify({
            ok: true,
            requireReview: policy.required,
            requireReviewSource: policy.source,
            requireReviewExplicit: policy.explicit,
          }),
        );
      }
      if (u.pathname === "/api/board/isolation" && req.method === "POST") {
        if (!isLocalOriginHeader(req.headers.origin) || !tokensEqual(req.headers["x-swarm-token"], csrfToken)) {
          return send(res, 403, "application/json", JSON.stringify({ ok: false, code: "FORBIDDEN", error: "Invalid CSRF token or origin" }));
        }
        const body = JSON.parse((await readBody(req)) || "{}");
        const rawMode = body.mode;
        const isAuto = rawMode === null || rawMode === undefined || rawMode === "" || String(rawMode).trim().toLowerCase() === "auto";
        const normMode = isAuto ? null : String(rawMode).trim().toLowerCase();
        if (!isAuto && normMode !== "worktree" && normMode !== "shared") {
          return send(
            res,
            400,
            "application/json",
            JSON.stringify({ ok: false, code: "INVALID_ISOLATION_MODE", error: 'mode must be "worktree", "shared", or "auto"' }),
          );
        }
        const targetSwarm = String(body.swarm || "default").trim() || "default";
        const targetProject = body.project ? String(body.project) : null;
        const store = await followMove(new SwarmStore(targetSwarm, { project: targetProject }));
        const force = Boolean(body.force);
        if (!force) {
          const preState = await store.view();
          const prevMode = isolationPolicy(preState).mode;
          const targetMode = isAuto ? "worktree" : normMode;
          const switchingToWorktree = targetMode === "worktree" && (prevMode === "shared" || normMode === "worktree");
          if (switchingToWorktree) {
            const safety = checkWorktreeSwitchSafety(preState.project || targetProject, preState, { force: false });
            if (!safety.ok) {
              return send(
                res,
                409,
                "application/json",
                JSON.stringify({
                  ok: false,
                  code: safety.code,
                  error: safety.detail,
                  dirtyFiles: safety.dirtyFiles,
                  activeSharedTaskIds: safety.activeSharedTaskIds,
                }),
              );
            }
          }
        }
        const policy = await store.update((state) => {
          if (isAuto) delete state.isolationMode;
          else state.isolationMode = normMode;
          pushEvent(
            state,
            "dashboard",
            "config",
            `dashboard set isolationMode=${isAuto ? "auto" : normMode}`,
          );
          return isolationPolicy(state);
        });
        return send(
          res,
          200,
          "application/json",
          JSON.stringify({
            ok: true,
            isolationMode: policy.mode,
            isolationSource: policy.source,
            isolationExplicit: policy.explicit,
          }),
        );
      }
      if (u.pathname === "/api/launch" && req.method === "POST") {
        if (!isLocalOriginHeader(req.headers.origin) || !tokensEqual(req.headers["x-swarm-token"], csrfToken)) {
          return send(res, 403, "application/json", JSON.stringify({ ok: false, code: "FORBIDDEN", message: "Invalid CSRF token or origin." }));
        }
        if (launchInFlight) {
          return send(res, 409, "application/json", JSON.stringify({ ok: false, code: "LAUNCH_IN_PROGRESS", message: "Another launch is already running. Wait a few seconds." }));
        }
        const body = JSON.parse((await readBody(req)) || "{}");
        const targetSwarm = String(body.swarm || "default").trim() || "default";
        const targetProject = body.project ? String(body.project) : null;
        const role = String(body.role || "worker").trim().toLowerCase();
        if (!["worker", "reviewer"].includes(role)) {
          return send(res, 400, "application/json", JSON.stringify({ ok: false, code: "INVALID_ROLE", message: "Role must be worker or reviewer." }));
        }
        const mode = body.mode === "mcp" ? "mcp" : "cli";
        const store = await followMove(new SwarmStore(targetSwarm, { project: targetProject }));
        const state = await store.view();
        const wave = boardWaveSummary(state);
        const rawCount = body.count == null || body.count === "auto"
          ? Math.max(1, Math.min(4, role === "reviewer" ? Math.max(1, wave.review) : wave.runnable || 1))
          : Number(body.count);
        if (!Number.isInteger(rawCount) || rawCount < 1 || rawCount > HARD_MAX_WORKERS) {
          return send(res, 400, "application/json", JSON.stringify({ ok: false, code: "INVALID_COUNT", message: `Worker count must be 1..${HARD_MAX_WORKERS}.` }));
        }
        const proj = state.project || targetProject;
        const sw = state.swarm || targetSwarm;
        const ops = supervisor.store.readBoardOps(proj, sw);
        const hasBodyTarget = Object.prototype.hasOwnProperty.call(body, "targetGemini");
        const desiredTarget = hasBodyTarget
          ? (body.targetGemini === "auto" ? null : normalizeTargetGemini(body.targetGemini))
          : (ops.targetGemini || null);
        if (hasBodyTarget) {
          ops.targetGemini = desiredTarget;
          supervisor.store.writeBoardOps(proj, sw, ops);
        }
        const liveInstances = await listLiveGeminiInstances();
        const targetSpec = resolveTargetGeminiSpec(desiredTarget, liveInstances);
        if (desiredTarget && targetSpec.missing) {
          return send(
            res,
            422,
            "application/json",
            JSON.stringify({
              ok: false,
              code: "TARGET_GEMINI_NOT_RUNNING",
              message: `所选 Gemini 实例（${desiredTarget.appName || "Gemini"}${desiredTarget.pid ? ` PID ${desiredTarget.pid}` : ""}）当前未运行，请重新选择或先启动该 Gemini 应用。`,
              remediation: remediationForCode("TARGET_GEMINI_NOT_RUNNING"),
              launchedNames: [],
              mode,
              wave,
            }),
          );
        }
        const recent = readRecentReservations(proj, sw);
        const requestedTaskId = body.taskId != null && Number.isInteger(Number(body.taskId)) && Number(body.taskId) > 0
          ? Number(body.taskId)
          : null;
        const targetTask = requestedTaskId != null
          ? (state.tasks || []).find((t) => t.id === requestedTaskId) || null
          : null;
        const names = requestedTaskId != null && rawCount === 1
          ? [nextFreshWorkerName(state, { role, swarm: sw, reservedNames: [...recent, ...(ops.spawnedNames || [])], ops })]
          : pickNextWorkerNames(state, rawCount, role, [...recent, ...(ops.spawnedNames || [])], sw, ops);
        const explicitFocus = body.focus ? String(body.focus).trim() : null;
        const doneIds = new Set((state.tasks || []).filter((t) => t.status === "done").map((t) => t.id));
        const runnableTodos = (state.tasks || [])
          .filter((t) => t.status === "todo" && !t.assignee && (t.dependsOn || []).every((d) => doneIds.has(d)))
          .sort((a, b) => (isCheckpointHandoverTask(b) ? 1 : 0) - (isCheckpointHandoverTask(a) ? 1 : 0) || a.id - b.id);
        const assignedTaskByIdx = names.map((_, idx) => {
          if (requestedTaskId != null && idx === 0) return targetTask;
          if (role === "worker" && requestedTaskId == null) return runnableTodos[idx] || null;
          return null;
        });

        const reservedByWorker = new Map();
        if (!body.dryRun) {
          const toReserve = names
            .map((name, idx) => ({ name, task: assignedTaskByIdx[idx] }))
            .filter((x) => x.task && x.task.status === "todo" && !x.task.assignee);
          if (toReserve.length) {
            await store.update((st) => {
              for (const { name, task: candidate } of toReserve) {
                const t = (st.tasks || []).find((x) => x.id === candidate.id);
                if (t && t.status === "todo" && !t.assignee) {
                  t.assignee = name;
                  t.updatedAt = new Date().toISOString();
                  pushEvent(st, "dashboard", "task_reserved", `dashboard reserved #${t.id} for ${name}`);
                  reservedByWorker.set(name, t.id);
                }
              }
            });
          }
        }

        const workers = names.map((name, idx) => {
          const assigned = assignedTaskByIdx[idx];
          const effectiveTaskId = requestedTaskId != null && idx === 0
            ? requestedTaskId
            : (assigned && (body.dryRun || reservedByWorker.get(name) === assigned.id) ? assigned.id : null);
          let workerFocus = explicitFocus;
          if (!workerFocus && assigned && effectiveTaskId != null && isCheckpointHandoverTask(assigned)) {
            workerFocus = buildHandoverFocusBrief({ task: assigned });
          }
          return {
            name,
            role,
            focus: workerFocus,
            mode,
            ...(effectiveTaskId != null ? { taskId: effectiveTaskId } : {}),
            ...(assigned?.title && effectiveTaskId != null ? { taskTitle: assigned.title } : {}),
          };
        });

        launchInFlight = true;
        try {
          const result = await launchFn({
            workers,
            project: proj,
            swarm: sw,
            mode,
            autoSend: body.autoSend !== false,
            autoRename: Boolean(body.autoRename),
            requireTaskMode: true,
            returnToPreviousChat: body.returnToPreviousChat !== false,
            requireReview: isReviewRequired(state),
            isolationMode: isolationPolicy(state).mode,
            ignoreKeyboardGuard: body.ignoreKeyboardGuard !== false,
            targetPid: targetSpec.targetPid,
            targetBundleId: targetSpec.targetBundleId,
            targetAppPath: targetSpec.targetAppPath,
            dryRun: Boolean(body.dryRun),
          });
          if (!body.dryRun) {
            const launchedEntries = (result.results || []).filter((r) => r.pasted || r.submitted || r.status === "launched");
            const launchedNameSet = new Set(launchedEntries.map((r) => r.name));
            const unlaunchedReservations = [...reservedByWorker.entries()].filter(([wName]) => !launchedNameSet.has(wName));
            if (unlaunchedReservations.length) {
              await store.update((st) => {
                for (const [wName, tId] of unlaunchedReservations) {
                  const t = (st.tasks || []).find((x) => x.id === tId);
                  if (t && t.status === "todo" && t.assignee === wName) {
                    t.assignee = null;
                    t.updatedAt = new Date().toISOString();
                  }
                }
              });
            }
            const launched = launchedEntries.map((r) => r.name);
            if (launched.length) {
              recordRecentReservations(proj, sw, launched);
              try {
                const ops = supervisor.store.readBoardOps(proj, sw);
                const nowAt = Date.now();
                ops.spawnedNames = [...(ops.spawnedNames || []), ...launched];
                ops.conversationIdByAgent = ops.conversationIdByAgent || {};
                ops.conversationBoundAtByAgent = ops.conversationBoundAtByAgent || {};
                ops.pendingLaunches = ops.pendingLaunches || [];
                for (const r of launchedEntries) {
                  if (r.conversationId) {
                    ops.conversationIdByAgent[r.name] = r.conversationId;
                    ops.conversationBoundAtByAgent[r.name] = nowAt;
                  }
                  const resTaskId = reservedByWorker.get(r.name);
                  ops.pendingLaunches.push({
                    name: r.name,
                    at: nowAt,
                    conversationId: r.conversationId || null,
                    role,
                    ...(resTaskId != null ? { taskId: resTaskId } : {}),
                  });
                  if (resTaskId != null) {
                    supervisor.store.clearCardsFor({ project: proj, swarm: sw, taskId: resTaskId });
                  }
                }
                supervisor.store.writeBoardOps(proj, sw, ops);
              } catch {
                // best-effort binding for live status
              }
            }
          }
          return send(res, result.ok ? 200 : 422, "application/json", JSON.stringify({ ...result, launchedNames: names, mode, wave }));
        } finally {
          launchInFlight = false;
        }
      }
      if (u.pathname === "/api") {
        const rawProject = u.searchParams.get("project") || null;
        if (rawProject) {
          const invalidUrlLike = rawProject.includes("](http") || rawProject.includes("http://") || rawProject.includes("https://");
          const existsDir = !invalidUrlLike && fs.existsSync(rawProject) && fs.statSync(rawProject).isDirectory();
          if (!existsDir) {
            return send(res, 400, "application/json", JSON.stringify({ error: `项目目录不存在或路径无效: ${rawProject}` }));
          }
        }
        const store = await followMove(new SwarmStore(u.searchParams.get("swarm") || "default", { project: rawProject }));
        const state = await store.view();
        const wave = getCachedWaveSummary(store.file, state);
        const system = {
          board: store.file,
          serverTime: new Date().toISOString(),
          clients: readJson(path.join(swarmHome(), "clients.json")) || {},
          hooks: readJson(path.join(swarmHome(), "hooks-seen.json")) || {},
          update: readJson(path.join(swarmHome(), "update-check.json")),
          notifyEnabled,
        };
        const live = supervisor && typeof supervisor.getBoardLiveAgents === "function"
          ? supervisor.getBoardLiveAgents(state.project || rawProject || null, state.swarm || "default", state)
          : null;
        const isoPolicy = isolationPolicy(state);
        const boardOps = supervisor.store.readBoardOps(state.project || rawProject || null, state.swarm || "default");
        const snap = snapshot(state, live);
        const wtById = new Map((state.tasks || []).map((t) => [t.id, t.worktree || null]));
        const rawById = new Map((state.tasks || []).map((t) => [t.id, t]));
        const nextHandoverWorkerName = nextFreshWorkerName(state, {
          role: "worker",
          swarm: state.swarm || "default",
          reservedNames: [...readRecentReservations(state.project || rawProject || null, state.swarm || "default"), ...(boardOps.spawnedNames || [])],
          ops: boardOps,
        });
        const tasksWithWorktree = Array.isArray(snap.tasks)
          ? snap.tasks.map((t) => {
              const rawTask = rawById.get(t.id) || t;
              const wt = t.worktree !== undefined ? t.worktree : wtById.get(t.id) || null;
              const isHandover = t.status === "todo" && !t.waitingOnDeps && isCheckpointHandoverTask(rawTask);
              const handoffPrompt = isHandover
                ? buildWorkerLaunchPrompt({
                    name: nextHandoverWorkerName,
                    role: "worker",
                    project: state.project || rawProject || null,
                    swarm: state.swarm || "default",
                    focus: buildHandoverFocusBrief({ task: rawTask }),
                    mode: "cli",
                    requireReview: isReviewRequired(state),
                    isolationMode: isoPolicy.mode,
                    taskId: t.id,
                    taskTitle: rawTask.title || t.title || null,
                  })
                : null;
              return { ...t, worktree: wt, isHandover, ...(handoffPrompt ? { handoffPrompt } : {}) };
            })
          : snap.tasks;
        return send(
          res,
          200,
          "application/json",
          JSON.stringify({
            ...snap,
            tasks: tasksWithWorktree,
            isolationMode: isoPolicy.mode,
            isolationSource: isoPolicy.source,
            isolationExplicit: isoPolicy.explicit,
            targetGemini: boardOps.targetGemini || null,
            wave,
            managerPrompt: buildManagerPrompt({
              project: state.project || u.searchParams.get("project") || null,
              swarm: state.swarm && state.swarm !== "default" ? state.swarm : "",
              goal: state.goal || "",
            }),
            system,
          }),
        );
      }
      if (u.pathname === "/") {
        return send(
          res,
          200,
          "text/html; charset=utf-8",
          PAGE.replace("__HEARTBEAT__", String(HEARTBEAT_MS)).replace("__CSRF__", csrfToken),
        );
      }
      send(res, 404, "text/plain", "Not found");
    } catch (err) {
      send(res, 500, "application/json", JSON.stringify({ error: err.message }));
    }
  });

  server.on("close", () => {
    if (watcherTimer) clearInterval(watcherTimer);
    supervisor.stop();
  });

  return { server, csrfToken, supervisor, pollBoardsForNotifications };
}

export async function startDashboard({ swarm = "default", project = null, open = true } = {}) {
  const url = dashboardUrl(swarm, project);
  if (await alive()) {
    console.log(`Swarm dashboard already running: ${url}`);
    if (open) openBrowser(url);
    return null;
  }
  const { server } = await createDashboardServer();
  await new Promise((resolve, reject) => {
    server.once("error", (err) =>
      reject(err.code === "EADDRINUSE" ? new Error(`Port ${DASHBOARD_PORT} is used by another program. Free it, or set SWARM_DASHBOARD_PORT.`) : err),
    );
    server.listen(DASHBOARD_PORT, "127.0.0.1", resolve);
  });
  console.log(`Swarm dashboard: ${url}\n(Ctrl+C to stop)`);
  if (open) openBrowser(url);
  return server;
}

function send(res, code, type, body) {
  res.writeHead(code, { "content-type": type, "cache-control": "no-store" });
  res.end(body);
}

/** Make sure the dashboard is running (in the background if needed) and return the link to this board. */
export async function ensureDashboard({ swarm = "default", project = null, open = false } = {}) {
  const url = dashboardUrl(swarm, project);
  if (process.env.SWARM_NO_DASHBOARD) return url; // tests: don't leave a server running
  if (!(await alive())) {
    spawn(process.execPath, [ENTRY, "dashboard", "--no-open"], { detached: true, stdio: "ignore", windowsHide: true }).unref();
    for (let i = 0; i < 40 && !(await alive()); i++) await sleep(150);
    if (!(await alive())) return null;
  }
  if (open) openBrowser(url);
  return url;
}

// ------------------------------------------------------------------------------------------- the page
// A dispatch board: ruled ledger, one lane per agent, and the wire of everything that happens.
// Ink on paper (or paper on ink in the dark), one signal colour, tabular figures. No framework.

const PAGE = String.raw`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Swarm · dispatch</title>
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 16'%3E%3Crect width='16' height='16' fill='%231c1b18'/%3E%3Crect x='3' y='3' width='4' height='4' fill='%23c2410c'/%3E%3Crect x='9' y='3' width='4' height='4' fill='%23f2eee5'/%3E%3Crect x='3' y='9' width='4' height='4' fill='%23f2eee5'/%3E%3Crect x='9' y='9' width='4' height='4' fill='%23f2eee5'/%3E%3C/svg%3E">
<style>
:root{
  --paper:#f2eee5; --paper2:#e8e2d4; --ink:#1c1b18; --ink2:#4b473f; --mute:#8b8475; --rule:#d2c9b7; --rule2:#e1dacb;
  --signal:#c2410c; --go:#3f6b3a; --hold:#a16207; --stop:#9f1239;
  --serif:"Iowan Old Style","Palatino Linotype",Palatino,"Book Antiqua",Georgia,serif;
  --mono:ui-monospace,"Cascadia Mono","SF Mono",Menlo,Consolas,monospace;
  --sans:system-ui,-apple-system,"Segoe UI",sans-serif;
}
@media (prefers-color-scheme:dark){:root:not([data-theme=light]){
  --paper:#12110e; --paper2:#1b1915; --ink:#ebe5d6; --ink2:#bdb5a3; --mute:#7f786a; --rule:#302c25; --rule2:#24211c;
  --signal:#f0782f; --go:#8db57f; --hold:#d6a23a; --stop:#e1567a;}}
:root[data-theme=dark]{
  --paper:#12110e; --paper2:#1b1915; --ink:#ebe5d6; --ink2:#bdb5a3; --mute:#7f786a; --rule:#302c25; --rule2:#24211c;
  --signal:#f0782f; --go:#8db57f; --hold:#d6a23a; --stop:#e1567a;}
*{box-sizing:border-box}
html,body{margin:0;background:var(--paper);color:var(--ink)}
body{font:14px/1.5 var(--sans);-webkit-font-smoothing:antialiased}
.num,time,code,.mono{font-family:var(--mono);font-variant-numeric:tabular-nums}
main{max-width:1440px;margin:0 auto;padding:22px 28px 48px}
@media (max-width:700px){main{padding:16px}}
.cap{font:600 11px/1 var(--sans);letter-spacing:.14em;text-transform:uppercase;color:var(--mute)}
button,select{font:inherit;color:inherit}
a{color:inherit}

/* masthead */
.mast{display:grid;grid-template-columns:minmax(0,1fr) auto;gap:8px 32px;align-items:end;padding-bottom:16px;border-bottom:3px double var(--ink)}
.bar0{grid-column:1/-1;display:flex;flex-wrap:wrap;gap:10px 18px;align-items:center}
.word{font:700 13px/1 var(--sans);letter-spacing:.32em}
.word i{display:inline-block;width:9px;height:9px;background:var(--signal);margin-right:8px;vertical-align:0}
.sel{background:transparent;border:1px solid var(--rule);padding:4px 8px;border-radius:0;max-width:460px}
#projectSel{max-width:230px;font-weight:600}
.live{display:inline-flex;gap:7px;align-items:center}
.pulse{width:7px;height:7px;border-radius:50%;background:var(--go)}
.live.on .pulse{animation:p 2s ease-in-out infinite}
.live.off .pulse{background:var(--mute)} .live.err .pulse{background:var(--stop)}
@keyframes p{50%{opacity:.25}}
.tools{margin-left:auto;display:flex;gap:6px}
.btn{background:transparent;border:1px solid var(--rule);padding:3px 10px;cursor:pointer}
.btn:hover{border-color:var(--ink)}
.btn[aria-pressed=true]{background:var(--ink);color:var(--paper);border-color:var(--ink)}
h1{font:400 clamp(26px,3.4vw,42px)/1.08 var(--serif);margin:14px 0 8px;letter-spacing:-.01em;text-wrap:balance}
.meta{display:flex;flex-wrap:wrap;gap:4px 18px;color:var(--ink2);font-size:12.5px}
.meta b{font-weight:600;color:var(--ink)}
.pct{text-align:right}
.pct .big{font:500 clamp(48px,6vw,76px)/.9 var(--mono);letter-spacing:-.04em}
.pct .big small{font-size:.42em;color:var(--mute);letter-spacing:0}
.pct .sub{margin-top:8px;color:var(--ink2);font-size:12.5px}

/* segmented progress: one cell per task */
.track{display:flex;gap:2px;height:10px;margin:14px 0 6px}
.track span{flex:1;background:var(--rule2);position:relative;overflow:hidden}
.track span i{position:absolute;inset:0 auto 0 0;background:var(--signal)}
.track .done{background:var(--ink)} .track .review{background:var(--hold)} .track .blocked{background:var(--stop)}
.legend{display:flex;flex-wrap:wrap;gap:14px;font-size:11.5px;color:var(--mute)}
.legend span::before{content:"";display:inline-block;width:9px;height:9px;margin-right:6px;vertical-align:-1px;background:var(--c)}

.alerts{margin:18px 0 0;border:1px solid var(--signal);border-left-width:5px;padding:10px 14px}
.alerts p{margin:3px 0;color:var(--ink)} .alerts .cap{color:var(--signal)}
.dispatch{margin:14px 0 0;padding:10px 14px;border:1px solid var(--rule);background:var(--paper2);display:flex;flex-wrap:wrap;gap:8px 12px;align-items:center}
.dispatch .btn.primary{background:var(--signal);color:#fff;border-color:var(--signal);font-weight:600}
.dispatch .btn.primary:disabled{opacity:.5;cursor:wait}
.dispatch .sel{padding:3px 8px;background:var(--paper);font-size:12.5px}
#targetGeminiSel{max-width:290px}
.dispatch .status{width:100%;font-size:12.5px;color:var(--ink2);margin-top:2px}
.dispatch .status.ok{color:var(--go)} .dispatch .status.err{color:var(--stop)}
.dispatch pre.fb{width:100%;margin:6px 0 0;padding:8px 10px;background:var(--paper);border:1px solid var(--rule);font:12px/1.45 var(--mono);white-space:pre-wrap;overflow-wrap:anywhere;max-height:220px;overflow:auto}

/* AI Supervisor console */
.supervisor{margin:12px 0 0;padding:10px 14px;border:1px solid var(--rule);background:var(--paper2)}
.supervisor-bar{display:flex;flex-wrap:wrap;gap:8px 12px;align-items:center}
.supervisor-pill{display:inline-flex;align-items:center;gap:6px;padding:2px 8px;border:1px solid var(--rule);font:600 11px/1.4 var(--mono)}
.supervisor-pill.on{border-color:var(--go);color:var(--go)} .supervisor-pill.warn{border-color:var(--hold);color:var(--hold)} .supervisor-pill.off{color:var(--mute)}
.supervisor-meta{font-size:12px;color:var(--ink2)}
.supervisor-actions{margin-left:auto;display:flex;flex-wrap:wrap;gap:6px}
.supervisor-msg{font-size:12px;color:var(--ink2);margin-top:6px}
.supervisor-msg.ok{color:var(--go)} .supervisor-msg.err{color:var(--stop)}
.supervisor-cards{margin-top:10px;display:grid;gap:8px}
.bcard{border:1px solid var(--signal);border-left-width:4px;background:var(--paper);padding:8px 12px}
.bcard.error{border-color:var(--stop)}
.bcard-h{display:flex;flex-wrap:wrap;gap:6px 10px;align-items:baseline;font-size:12.5px}
.bcard-h b{font-weight:600}
.bcard-p{margin:4px 0;font-size:12.5px;color:var(--ink2)}
.bcard-btns{display:flex;flex-wrap:wrap;gap:6px;margin-top:6px}
.supervisor-details{margin-top:8px;border-top:1px dotted var(--rule);padding-top:6px}
.supervisor-details summary{cursor:pointer;font-size:12px;color:var(--ink2)}
.supervisor-grid{display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1fr);gap:14px;margin-top:8px}
@media (max-width:900px){.supervisor-grid{grid-template-columns:1fr}}
.supervisor-list{list-style:none;margin:4px 0 0;padding:0;max-height:190px;overflow:auto;font-size:12px}
.supervisor-list li{padding:4px 0;border-bottom:1px dotted var(--rule2);display:flex;gap:8px;justify-content:space-between}
.supervisor-list li span.t{color:var(--mute);white-space:nowrap}

/* layout */
.cols{display:grid;grid-template-columns:minmax(0,1.75fr) minmax(320px,1fr);gap:0 36px;margin-top:22px}
@media (max-width:1100px){.cols{grid-template-columns:1fr}}
section{margin-top:26px}
section>header{display:flex;align-items:baseline;gap:12px;border-bottom:1px solid var(--ink);padding-bottom:6px;margin-bottom:2px}
section>header h2{font:600 12px/1 var(--sans);letter-spacing:.18em;text-transform:uppercase;margin:0}
section>header .cap{margin-left:auto;letter-spacing:.06em;text-transform:none;font-weight:400;font-size:12px}
.empty{color:var(--mute);padding:14px 0;font-style:italic;font-family:var(--serif)}

/* crew lanes */
.lane{display:grid;grid-template-columns:minmax(150px,1.1fr) 92px minmax(0,2.2fr) 128px 74px;gap:14px;align-items:center;padding:11px 0;border-bottom:1px dotted var(--rule)}
@media (max-width:820px){.lane{grid-template-columns:1fr auto;}.lane .strip,.lane .seen{display:none}.lane .job{grid-column:1/-1}}
.who b{font:600 14px/1.2 var(--mono)} .who .cap{display:block;margin-top:4px;letter-spacing:.08em;font-size:10px}
.sw{display:inline-block;width:8px;height:8px;margin-right:7px;vertical-align:1px}
.state{font:700 10.5px/1 var(--sans);letter-spacing:.14em}
.state.working{color:var(--signal)} .state.waiting,.state.active{color:var(--go)} .state.stopped{color:var(--hold)} .state.left{color:var(--mute);text-decoration:line-through}
.job .t{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.job .t .mono{color:var(--mute)}
.rule{height:3px;background:var(--rule2);margin:6px 0 4px;position:relative}
.rule i{position:absolute;inset:0 auto 0 0;background:var(--signal)}
.job .d{font-size:11.5px;color:var(--ink2)}
.owe{color:var(--signal);font-weight:600}
.strip svg{display:block;width:128px;height:26px}
.strip rect{fill:var(--ink2)} .strip line{stroke:var(--rule)}
.seen{text-align:right;color:var(--mute);font-size:12px}

/* ledger */
table{width:100%;border-collapse:collapse}
th{font:600 10.5px/1 var(--sans);letter-spacing:.14em;text-transform:uppercase;color:var(--mute);text-align:left;padding:10px 8px 8px 0}
td{padding:9px 8px 9px 0;border-top:1px dotted var(--rule);vertical-align:top}
tr.row{cursor:pointer} tr.row:hover td{background:var(--paper2)}
tr.blocked td:first-child{box-shadow:inset 3px 0 var(--stop)}
td.n{width:46px;color:var(--mute)} td.p{width:150px} td.w{width:130px;white-space:nowrap} td.s{width:96px} td.u{width:70px;color:var(--mute);text-align:right}
.st{font:700 10px/1 var(--sans);letter-spacing:.12em;text-transform:uppercase}
.st.done{color:var(--go)} .st.in_progress{color:var(--signal)} .st.review{color:var(--hold)} .st.blocked{color:var(--stop)} .st.todo{color:var(--ink2)} .st.cancelled{color:var(--mute);text-decoration:line-through}
.tiny{font-size:11.5px;color:var(--mute)}
tr.more td{border-top:none;padding-top:0}
.detail{display:grid;grid-template-columns:110px 1fr;gap:4px 14px;padding:4px 0 14px;font-size:13px}
.detail dt{color:var(--mute);font-size:11.5px;padding-top:2px} .detail dd{margin:0;white-space:pre-wrap;overflow-wrap:anywhere}
.detail ul{margin:0;padding-left:16px}

/* messages */
.msg{padding:10px 0;border-bottom:1px dotted var(--rule);display:grid;grid-template-columns:auto 1fr auto;gap:2px 12px}
.msg .h{font-size:12px} .msg .h b{font-family:var(--mono);font-weight:600}
.msg .c{grid-column:1/-1;font-family:var(--serif);font-size:15px;line-height:1.45;overflow-wrap:anywhere;display:-webkit-box;-webkit-line-clamp:4;-webkit-box-orient:vertical;overflow:hidden;cursor:pointer}
.msg.open .c{display:block;cursor:auto}
.thread{border-bottom:1px solid var(--rule);padding-bottom:4px}
.thread .msg{border-bottom:none}
.msg.reply{margin-left:26px;padding:6px 0 6px 14px;border-left:2px solid var(--rule)}
.msg.reply .c{font-size:14px}
.msg .tag{font:700 10px/1.6 var(--sans);letter-spacing:.1em;text-transform:uppercase}
.tag.await{color:var(--signal)} .tag.ok{color:var(--go)} .tag.fyi,.tag.re{color:var(--mute)}

/* wire */
.filters{display:flex;flex-wrap:wrap;gap:6px;padding:10px 0 6px}
.chip{border:1px solid var(--rule);background:transparent;padding:2px 9px;font-size:12px;cursor:pointer}
.chip[aria-pressed=true]{border-color:var(--ink);background:var(--ink);color:var(--paper)}
.wire{list-style:none;margin:0;padding:0;max-height:640px;overflow:auto;border-top:1px dotted var(--rule)}
.wire li{display:grid;grid-template-columns:62px 16px minmax(0,1fr);gap:8px;padding:6px 4px 6px 0;border-bottom:1px dotted var(--rule2);font-size:12.5px}
.wire li time{color:var(--mute);font-size:11.5px;padding-top:1px}
.wire .g{color:var(--mute);text-align:center}
.wire li.fresh{animation:f 2.4s ease-out}
@keyframes f{from{background:color-mix(in srgb,var(--signal) 18%,transparent)}to{background:transparent}}
.wire .by{font-family:var(--mono);font-weight:600}

/* side panels */
.kv{display:grid;grid-template-columns:auto 1fr;gap:5px 14px;padding:10px 0;font-size:12.5px}
.kv dt{color:var(--mute)} .kv dd{margin:0;text-align:right;font-family:var(--mono);overflow-wrap:anywhere}
.lock,.note{padding:8px 0;border-bottom:1px dotted var(--rule);font-size:12.5px}
.note summary{cursor:pointer;font-family:var(--mono);font-weight:600}
.note pre{white-space:pre-wrap;font:13px/1.5 var(--serif);margin:8px 0 2px;color:var(--ink2)}
footer{margin-top:40px;padding-top:12px;border-top:1px solid var(--rule);display:flex;flex-wrap:wrap;gap:6px 22px;color:var(--mute);font-size:12px}
:focus-visible{outline:2px solid var(--signal);outline-offset:2px}
</style>
</head>
<body>
<main>
  <div class="mast">
    <div class="bar0">
      <span class="word"><i></i>SWARM</span>
      <select class="sel" id="projectSel" aria-label="Project" title="切换项目（自动扫描本机工作区 .swarm 目录）"></select>
      <select class="sel" id="board" aria-label="Board" title="切换当前项目下的看板"></select>
      <button class="btn cap" id="addProjectBtn" type="button" title="手动添加本机任意目录的项目到看板切换器">+ 项目</button>
      <span class="live on cap" id="live"><span class="pulse"></span><span id="liveText">live</span></span>
      <div class="tools">
        <button class="btn cap" id="pause" aria-pressed="false">Pause</button>
        <button class="btn cap" id="theme" title="Light / dark">◐</button>
      </div>
    </div>
    <div>
      <h1 id="goal">Connecting…</h1>
      <div class="meta" id="meta"></div>
    </div>
    <div class="pct"><div class="big num" id="pct">0<small>%</small></div><div class="sub num" id="counts"></div></div>
  </div>
  <div class="track" id="track"></div>
  <div class="legend"><span style="--c:var(--ink)">done</span><span style="--c:var(--hold)">review</span><span style="--c:var(--signal)">in progress (fill = % done)</span><span style="--c:var(--stop)">blocked</span><span style="--c:var(--rule2)">not started</span></div>
  <div class="dispatch" id="dispatchBar">
    <span class="cap" id="waveBadge">本波可执行 0 项 · 零 MCP Stop-on-Idle</span>
    <button class="btn" id="requireReviewBtn" type="button" aria-pressed="false" title="开启后，Worker 结单前必须先调用已启用的外部本地 Harness（按其 Skill / CLI / 协议执行，禁内置子代理）进行独立只读审查并提供 --review PASS 与 --review-ref，否则 swarmctl done 会直接拦截拒单">🛡️ 必审: 关</button>
    <button class="btn" id="isolationModeBtn" type="button" aria-pressed="true" title="开启后（默认），每个并行 Worker 在 .swarm/worktrees/t<id> 独立 git worktree 内编写和测试，结单时自动串行合流回主干并清理；关闭则退回共享工作区模式">🌿 Worktree: 开</button>
    <select class="sel" id="targetGeminiSel" aria-label="Target Gemini App" title="选择本看板启动窗口与 Supervisor 自动接管的目标 Gemini 实例">
      <option value="auto">🎯 Gemini: 检测中…</option>
    </select>
    <select class="sel" id="launchCount" aria-label="Count">
      <option value="auto">自动匹配</option>
      <option value="1">1 个窗口</option>
      <option value="2">2 个窗口</option>
      <option value="3">3 个窗口</option>
      <option value="4">4 个窗口</option>
      <option value="5">5 个窗口</option>
      <option value="6">6 个窗口</option>
      <option value="7">7 个窗口</option>
      <option value="8">8 个窗口</option>
      <option value="9">9 个窗口</option>
      <option value="10">10 个窗口</option>
      <option value="11">11 个窗口</option>
      <option value="12">12 个窗口</option>
      <option value="13">13 个窗口</option>
      <option value="14">14 个窗口</option>
      <option value="15">15 个窗口</option>
    </select>
    <button class="btn primary" id="launchBtn" type="button">启动本波</button>
    <button class="btn" id="notifyBtn" type="button" aria-pressed="true" title="波次完成/全部done/受阻时弹 macOS 系统通知">🔔 通知: 开</button>
    <div class="status" id="launchStatus" hidden></div>
    <pre class="fb" id="launchFallback" hidden></pre>
  </div>
  <div class="supervisor" id="supervisorPanel">
    <div class="supervisor-bar">
      <span class="cap">Swarm Supervisor (0%→100%)</span>
      <span class="supervisor-pill off" id="supervisorPill">连接中…</span>
      <span class="supervisor-meta mono" id="supervisorMeta"></span>
      <div class="supervisor-actions">
        <button class="btn" id="supervisorBoardToggleBtn" type="button" title="切换当前选中看板是否启用 Supervisor 自动调度">🤖 本看板: 自动调度</button>
        <button class="btn" id="supervisorToggleBtn" type="button">⏸ 暂停调度</button>
        <button class="btn" id="supervisorScanBtn" type="button">🔍 立即巡检</button>
        <button class="btn" id="supervisorWakeMgrBtn" type="button" title="汇总当前看板全部阶段进度与受阻项，拉起干净终验 Manager 窗口执行终验与结项">👑 唤醒终验 Manager</button>
      </div>
    </div>
    <div class="supervisor-msg" id="supervisorMsg" hidden></div>
    <div class="supervisor-msg err" id="supervisorConflicts" hidden></div>
    <div class="supervisor-cards" id="supervisorCards" hidden></div>
    <details class="supervisor-details" id="supervisorDetails">
      <summary id="supervisorDetailsSum">查看全仓看板调度概览与 Supervisor 决策时间线</summary>
      <div class="supervisor-grid">
        <div>
          <div class="cap">全仓看板 0%→100% 调度概览</div>
          <ul class="supervisor-list" id="supervisorBoards"></ul>
        </div>
        <div>
          <div class="cap">Supervisor 近期动作与决策</div>
          <ul class="supervisor-list" id="supervisorTimeline"></ul>
        </div>
      </div>
    </details>
  </div>
  <div class="alerts" id="alerts" hidden><span class="cap">Needs attention</span><div id="alertList"></div></div>

  <div class="cols">
    <div>
      <section><header><h2>Crew</h2><span class="cap" id="crewNote"></span></header><div id="crew"></div></section>
      <section><header><h2>Ledger</h2><span class="cap">click a row for its brief, notes, files and result</span></header>
        <table><thead><tr><th>No.</th><th>Task</th><th>Owner</th><th>State</th><th>Progress</th><th style="text-align:right">Moved</th></tr></thead><tbody id="ledger"></tbody></table>
      </section>
      <section><header><h2>Conversations</h2><span class="cap" id="msgNote"></span></header><div class="filters" id="convoWho"></div><div id="messages"></div></section>
    </div>
    <div>
      <section><header><h2>Wire</h2><span class="cap" id="wireNote"></span></header>
        <div class="filters" id="kinds"></div><div class="filters" id="people" style="padding-top:0"></div>
        <ul class="wire" id="wire"></ul>
      </section>
      <section><header><h2>Locks</h2><span class="cap" id="lockNote"></span></header><div id="locks"></div></section>
      <section><header><h2>Shared notes</h2></header><div id="notes"></div></section>
      <section><header><h2>Under the hood</h2></header><dl class="kv" id="engine"></dl><div id="clients"></div></section>
    </div>
  </div>
  <footer><span id="boardPath"></span><span id="updated"></span></footer>
</main>
<script>
const $ = (id) => document.getElementById(id);
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"})[c]);
const rel = (iso) => { if (!iso) return "—"; const s = Math.max(0, Math.round((Date.now() - Date.parse(iso)) / 1000)); return s < 60 ? s + "s" : s < 3600 ? Math.round(s / 60) + "m" : s < 86400 ? Math.round(s / 3600) + "h" : Math.round(s / 86400) + "d"; };
const clock = (iso) => new Date(iso).toLocaleTimeString([], { hour12: false });
const HEARTBEAT = __HEARTBEAT__; // ms; past twice this an agent's progress counts as overdue
const CSRF = "__CSRF__";
const INKS = ["#c2410c", "#3f6b3a", "#9f1239", "#0f766e", "#a16207", "#6b4f2a", "#7c2d12", "#57534e"];
const colorOf = (name) => { let h = 0; for (const ch of String(name)) h = (h * 31 + ch.charCodeAt(0)) >>> 0; return name === "swarm" ? "var(--mute)" : INKS[h % INKS.length]; };
const GLYPH = { join: "→", leave: "←", task_created: "+", task_claimed: "▸", task_done: "✓", task_review: "◇", task_blocked: "!", task_cancelled: "×", task_todo: "↺", task_returned: "↺", task_updated: "·", message: "✉", lock: "⌗", unlock: "⌗", note: "¶", round: "↻", finish: "■", update: "⇡" };
const KINDS = { all: () => true, tasks: (t) => t.startsWith("task"), messages: (t) => t === "message", presence: (t) => t === "join" || t === "leave", files: (t) => t === "lock" || t === "unlock" };

const params = new URLSearchParams(location.search);
let board = { swarm: params.get("swarm") || "default", project: params.get("project") || null };
let selectedProject = board.project || "__ALL__";
let allBoards = [];
let paused = false, kind = "all", people = new Set(), open = new Set(), seen = new Set(), first = true, last = null;

function switchToBoard(nextBoard) {
  board = { swarm: nextBoard.swarm || "default", project: nextBoard.project || null };
  const q = new URLSearchParams();
  if (board.swarm !== "default") q.set("swarm", board.swarm);
  if (board.project) q.set("project", board.project);
  history.replaceState(null, "", q.size ? "?" + q : location.pathname);
  seen.clear(); first = true; people.clear();
  $("launchStatus").hidden = true; $("launchStatus").textContent = "";
  $("launchFallback").hidden = true; $("launchFallback").textContent = "";
  if (supervisorState) renderSupervisor(supervisorState);
  load();
  loadGeminiInstances();
}

const root = document.documentElement;
try { const t = localStorage.getItem("swarm-theme"); if (t) root.dataset.theme = t; } catch {}
$("theme").onclick = () => { const dark = getComputedStyle(root).getPropertyValue("--paper").trim() === "#12110e"; root.dataset.theme = dark ? "light" : "dark"; try { localStorage.setItem("swarm-theme", root.dataset.theme); } catch {} };
$("pause").onclick = () => { paused = !paused; $("pause").setAttribute("aria-pressed", paused); $("pause").textContent = paused ? "Resume" : "Pause"; setLive(); };
$("projectSel").onchange = (e) => {
  selectedProject = e.target.value;
  renderProjectAndBoardSelectors(allBoards, { forceRender: true });
  if (selectedProject !== "__ALL__") {
    const targetProj = selectedProject === "__GLOBAL__" ? null : selectedProject;
    if ((board.project || null) !== targetProj) {
      const candidates = allBoards.filter((b) => (b.project || null) === targetProj);
      if (candidates.length) {
        switchToBoard(candidates[0]);
        renderProjectAndBoardSelectors(allBoards, { forceRender: true });
      }
    }
  }
};
$("board").onchange = (e) => {
  const next = JSON.parse(e.target.value);
  if (selectedProject !== "__ALL__") {
    selectedProject = next.project || "__GLOBAL__";
  }
  switchToBoard(next);
  renderProjectAndBoardSelectors(allBoards, { forceRender: true });
};
$("addProjectBtn").onclick = async () => {
  const input = window.prompt("请输入要接入看板的项目目录路径（支持 ~ 开头，如 ~/Projects/my-app）：", "");
  if (!input || !input.trim()) return;
  try {
    const r = await fetch("/api/projects/add", {
      method: "POST",
      headers: { "content-type": "application/json", "x-swarm-token": CSRF },
      body: JSON.stringify({ path: input.trim() }),
    });
    const d = await r.json();
    if (!d.ok) {
      window.alert("添加项目失败：" + (d.error || "未知错误"));
      return;
    }
    allBoards = Array.isArray(d.boards) ? d.boards : allBoards;
    selectedProject = d.root;
    const firstBoard = (d.projectBoards && d.projectBoards[0]) || { swarm: "default", project: d.root };
    switchToBoard(firstBoard);
    renderProjectAndBoardSelectors(allBoards, { forceRender: true });
  } catch (err) {
    window.alert("添加项目请求失败：" + err.message);
  }
};
$("requireReviewBtn").onclick = async () => {
  const btn = $("requireReviewBtn");
  const cur = btn.getAttribute("aria-pressed") === "true";
  btn.disabled = true;
  try {
    const r = await (await fetch("/api/board/require-review", {
      method: "POST",
      headers: { "content-type": "application/json", "x-swarm-token": CSRF },
      body: JSON.stringify({ swarm: board.swarm, project: board.project, enabled: !cur }),
    })).json();
    if (r.ok) {
      btn.setAttribute("aria-pressed", String(Boolean(r.requireReview)));
      btn.textContent = r.requireReview ? "🛡️ 必审: 开" : "🛡️ 必审: 关";
      load();
    }
  } catch {} finally { btn.disabled = false; }
};
function renderIsolationBtn(mode, source) {
  const btn = $("isolationModeBtn");
  if (!btn) return;
  const isWt = mode !== "shared";
  btn.setAttribute("aria-pressed", String(isWt));
  btn.textContent = isWt
    ? (source === "default" ? "🌿 Worktree: 开(默认)" : "🌿 Worktree: 开")
    : "🌿 Worktree: 关";
}
$("isolationModeBtn").onclick = async () => {
  const btn = $("isolationModeBtn");
  const cur = btn.getAttribute("aria-pressed") === "true";
  const nextMode = cur ? "shared" : "worktree";
  btn.disabled = true;
  try {
    const r = await (await fetch("/api/board/isolation", {
      method: "POST",
      headers: { "content-type": "application/json", "x-swarm-token": CSRF },
      body: JSON.stringify({ swarm: board.swarm, project: board.project, mode: nextMode }),
    })).json();
    if (r.ok) {
      renderIsolationBtn(r.isolationMode, r.isolationSource);
      load();
    } else {
      window.alert("切换 Worktree 模式被拦截：" + (r.error || r.code || "主仓仍有未提交改动或进行中的 shared 任务"));
      load();
    }
  } catch {} finally { btn.disabled = false; }
};
$("notifyBtn").onclick = async () => {
  const cur = $("notifyBtn").getAttribute("aria-pressed") === "true";
  try {
    const r = await (await fetch("/api/notify", { method: "POST", headers: { "content-type": "application/json", "x-swarm-token": CSRF }, body: JSON.stringify({ enabled: !cur }) })).json();
    if (r.ok) { $("notifyBtn").setAttribute("aria-pressed", String(r.notifyEnabled)); $("notifyBtn").textContent = r.notifyEnabled ? "🔔 通知: 开" : "🔕 通知: 关"; }
  } catch {}
};
$("launchBtn").onclick = async () => {
  const btn = $("launchBtn"), st = $("launchStatus"), fb = $("launchFallback");
  btn.disabled = true; st.hidden = false; st.className = "status"; fb.hidden = true;
  st.textContent = "正在拉起 Gemini App 窗口（约 3~5 秒，请暂时不要动键鼠）…";
  try {
    const role = "worker";
    const rawCount = $("launchCount").value;
    const count = rawCount === "auto" ? "auto" : Number(rawCount);
    const chosenTarget = getSelectedTargetGeminiPayload();
    const r = await fetch("/api/launch", {
      method: "POST",
      headers: { "content-type": "application/json", "x-swarm-token": CSRF },
      body: JSON.stringify({ swarm: board.swarm, project: board.project, role, count, mode: "cli", ...(chosenTarget !== undefined ? { targetGemini: chosenTarget } : {}) }),
    });
    const res = await r.json();
    if (res.ok) {
      st.className = "status ok";
      const renamedCount = Array.isArray(res.results) ? res.results.filter((r) => r.renamed).length : 0;
      const renameTag = renamedCount > 0 ? "已自动命名 " + renamedCount + " 个会话 · " : "";
      const targetTag = res.geminiAppName ? " @ " + res.geminiAppName + (res.geminiPid ? "(" + res.geminiPid + ")" : "") : "";
      st.textContent = "已启动 " + (res.launchedNames || []).join(", ") + targetTag + "（" + renameTag + "零 MCP swarmctl + gbatch + 无活休眠）";
      load();
    } else {
      st.className = "status err";
      if (r.status === 403 && res.code === "FORBIDDEN") {
        st.textContent = "看板服务刚更新重启，请按 ⌘R 刷新页面后再点启动。";
        return;
      }
      const details = Array.isArray(res.results) && res.results.length
        ? " [" + res.results.map((r) => r.name + ": folder=" + (r.connectedFolderDetected ? "✓" : "✗") + " paste=" + (r.pasted ? "✓" : "✗") + " send=" + (r.submitted ? "✓" : "✗") + (r.note ? " (" + r.note + ")" : "")).join("; ") + "]"
        : "";
      st.textContent = (res.message || res.code || "启动失败") + details + (res.remediation ? " — " + res.remediation : "");
      if (res.prompts && res.prompts.length) {
        fb.hidden = false;
        fb.textContent = res.prompts.map((p) => "=== " + p.name + " ===\n" + p.prompt).join("\n\n");
      }
    }
  } catch (err) {
    st.className = "status err"; st.textContent = "请求失败: " + err.message;
  } finally { btn.disabled = false; }
};
const openMsgs = new Set();
$("convoWho").onclick = (e) => { const b = e.target.closest("[data-w]"); if (b) { convoWho = b.dataset.w || null; convoLimit = 20; if (last) messages(last); } };
$("messages").onclick = (e) => { if (e.target.id === "more") { convoLimit += 20; return messages(last); } const m = e.target.closest(".msg"); if (!m || getSelection().toString()) return; const id = Number(m.dataset.m); openMsgs.has(id) ? openMsgs.delete(id) : openMsgs.add(id); m.classList.toggle("open"); };
async function copyPlainText(text) {
  if (!text) return false;
  try {
    if (navigator.clipboard && navigator.clipboard.writeText) {
      await navigator.clipboard.writeText(text);
      return true;
    }
  } catch {}
  try {
    const ta = document.createElement("textarea");
    ta.value = text;
    ta.style.position = "fixed";
    ta.style.opacity = "0";
    document.body.appendChild(ta);
    ta.select();
    const ok = document.execCommand("copy");
    document.body.removeChild(ta);
    return ok;
  } catch {
    return false;
  }
}

$("ledger").onclick = async (e) => {
  const actBtn = e.target.closest("button[data-task-act]");
  if (actBtn && last) {
    e.stopPropagation();
    const tid = Number(actBtn.dataset.taskId);
    const task = (last.tasks || []).find((x) => x.id === tid);
    if (actBtn.dataset.taskAct === "copy_handoff" && task && task.handoffPrompt) {
      const ok = await copyPlainText(task.handoffPrompt);
      setSupervisorMsg(ok ? "已复制 #" + tid + " 的干净新窗接力提示词到剪贴板，可直接粘贴到新对话。" : "复制失败，请手动复制 Notes 中的接力说明。", ok ? "ok" : "err");
      return;
    }
    if (actBtn.dataset.taskAct === "launch_handoff" && task) {
      actBtn.disabled = true;
      setSupervisorMsg("正在为 #" + tid + " 开启干净新窗并注入检查点交接上下文…", "");
      try {
        const chosenTarget = getSelectedTargetGeminiPayload();
        const r = await fetch("/api/launch", {
          method: "POST",
          headers: { "content-type": "application/json", "x-swarm-token": CSRF },
          body: JSON.stringify({ swarm: board.swarm, project: board.project, role: "worker", count: 1, taskId: tid, mode: "cli", ...(chosenTarget !== undefined ? { targetGemini: chosenTarget } : {}) }),
        });
        const d = await r.json();
        if (d.ok) {
          setSupervisorMsg("已为 #" + tid + " 开启干净新窗「" + ((d.launchedNames && d.launchedNames[0]) || "worker") + "」携带交接上下文续跑！", "ok");
          load();
          loadSupervisor();
        } else if (r.status === 403) {
          setSupervisorMsg("看板服务刚更新重启，请按 ⌘R 刷新页面后再试。", "err");
        } else {
          setSupervisorMsg("开新窗失败: " + (d.message || d.code || "未知错误"), "err");
        }
      } catch (err) {
        setSupervisorMsg("开新窗请求失败: " + err.message, "err");
      } finally {
        actBtn.disabled = false;
      }
      return;
    }
  }
  const tr = e.target.closest("tr.row"); if (!tr) return; const id = Number(tr.dataset.id); open.has(id) ? open.delete(id) : open.add(id); if (last) ledger(last);
};

function setLive(err) { const el = $("live"); el.className = "live cap " + (err ? "err" : paused ? "off" : "on"); $("liveText").textContent = err ? "disconnected" : paused ? "paused" : "live"; }

let prevProjectsHtml = "";
let prevBoardsHtml = "";
function renderProjectAndBoardSelectors(rawList, { forceRender = false } = {}) {
  const key = (b) => JSON.stringify({ swarm: b.swarm, project: b.project || null });
  const list = Array.isArray(rawList) ? rawList.slice() : [];
  const cur = key(board);
  if (!list.some((b) => key(b) === cur)) {
    list.unshift({ ...board, total: 0, done: 0, finished: false, label: (board.project ? board.project.split(/[\\/]/).pop() : board.swarm) + " (this board)" });
  }
  allBoards = list;

  // Build project list grouped by project root
  const projMap = new Map();
  for (const b of list) {
    const pid = b.project || "__GLOBAL__";
    if (!projMap.has(pid)) {
      const name = b.project ? b.project.split(/[\\/]/).filter(Boolean).pop() : "全局 (global)";
      projMap.set(pid, { id: pid, name, total: 0, unfinished: 0, running: 0 });
    }
    const g = projMap.get(pid);
    g.total += 1;
    if (b.total > 0 && !b.finished) g.unfinished += 1;
    if (b.activeRunning > 0) g.running += b.activeRunning;
  }
  const projEntries = [...projMap.values()].sort((a, b) => {
    const aGlob = a.id === "__GLOBAL__" ? 1 : 0;
    const bGlob = b.id === "__GLOBAL__" ? 1 : 0;
    if (aGlob !== bGlob) return aGlob - bGlob;
    if (b.running !== a.running) return b.running - a.running;
    if (b.unfinished !== a.unfinished) return b.unfinished - a.unfinished;
    return a.name.localeCompare(b.name, "zh-Hans-CN");
  });

  if (selectedProject !== "__ALL__" && !projMap.has(selectedProject)) {
    selectedProject = board.project || "__ALL__";
  }

  const projOptions = [
    ...projEntries.map((p) => {
      const icon = p.id === "__GLOBAL__" ? "🌐 " : "📁 ";
      const statusTag = p.running > 0 ? " · " + p.running + "跑" : p.unfinished > 0 ? " · " + p.unfinished + "进行中" : "";
      const text = icon + p.name + " (" + p.total + statusTag + ")";
      return '<option value="' + esc(p.id) + '"' + (selectedProject === p.id ? " selected" : "") + ">" + esc(text) + "</option>";
    }),
    '<option value="__ALL__"' + (selectedProject === "__ALL__" ? " selected" : "") + ">📋 全部项目 (" + list.length + ")</option>",
  ].join("");

  if ((forceRender || projOptions !== prevProjectsHtml) && document.activeElement !== $("projectSel")) {
    prevProjectsHtml = projOptions;
    $("projectSel").innerHTML = projOptions;
  }

  const visibleBoards = selectedProject === "__ALL__"
    ? list
    : list.filter((b) => (b.project || "__GLOBAL__") === selectedProject);
  const finalBoards = visibleBoards.length ? visibleBoards : list;
  const nextHtml = finalBoards.map((b) => '<option value="' + esc(key(b)) + '"' + (key(b) === cur ? " selected" : "") + ">" + esc(b.label) + "</option>").join("");
  if ((forceRender || nextHtml !== prevBoardsHtml) && document.activeElement !== $("board")) {
    prevBoardsHtml = nextHtml;
    $("board").innerHTML = nextHtml;
  }
}

async function loadBoards() {
  try {
    const list = await (await fetch("/api/boards", { cache: "no-store" })).json();
    renderProjectAndBoardSelectors(list);
  } catch {}
}

async function load() {
  if (paused) return;
  const q = new URLSearchParams({ swarm: board.swarm }); if (board.project) q.set("project", board.project);
  let d;
  try { d = await (await fetch("/api?" + q, { cache: "no-store" })).json(); } catch { setLive(true); return; }
  if (d.error) { setLive(true); $("goal").textContent = d.error; return; }
  setLive(false); last = d; render(d); first = false;
}

function render(d) {
  const t = d.totals;
  document.title = t.percent + "% · " + (d.goal || "Swarm");
  $("goal").textContent = d.goal || "No goal yet: waiting for a manager";
  $("meta").innerHTML = [
    d.project ? "<span>Project <b class=mono>" + esc(d.project) + "</b></span>" : "<span>Global board <b class=mono>" + esc(d.swarm) + "</b></span>",
    "<span>Round <b class=num>" + d.round + "</b></span>",
    "<span>Started <b>" + rel(d.createdAt) + " ago</b></span>",
    d.finished ? '<span style="color:var(--go)"><b>Finished ' + rel(d.finishedAt) + " ago</b></span>" : "",
  ].join("");
  $("pct").innerHTML = t.percent + "<small>%</small>";
  $("counts").textContent = t.done + "/" + t.tasks + " done · " + t.inProgress + " moving · " + t.review + " in review · " + t.todo + " queued" + (t.blocked ? " · " + t.blocked + " blocked" : "");
  const live = d.tasks.filter((x) => x.status !== "cancelled");
  $("track").innerHTML = live.length ? live.map((x) => '<span class="' + x.status + '" title="#' + x.id + " " + esc(x.title) + " — " + x.status.replace("_", " ") + '">' + (x.status === "in_progress" ? '<i style="width:' + x.progress + '%"></i>' : "") + "</span>").join("") : "<span></span>";
  $("alerts").hidden = !d.alerts.length; $("alertList").innerHTML = d.alerts.map((a) => "<p>" + esc(a) + "</p>").join("");
  if (d.wave) {
    const w = d.wave;
    $("waveBadge").textContent = "本波可执行 " + w.runnable + " 项" + (w.waitingDeps ? " · 等依赖 " + w.waitingDeps + " 项" : "") + (w.review ? " · 待Review " + w.review + " 项" : "") + " · 零 MCP Stop-on-Idle";
    const autoOpt = $("launchCount").querySelector('option[value="auto"]');
    if (autoOpt) autoOpt.textContent = "自动 (" + Math.max(1, w.suggestedCount || 1) + " 窗口)";
  }
  if (typeof d.requireReview === "boolean") {
    const rbtn = $("requireReviewBtn");
    rbtn.setAttribute("aria-pressed", String(d.requireReview));
    rbtn.textContent = d.requireReview
      ? (d.requireReviewSource === "notes" ? "🛡️ 必审: 开(自动)" : "🛡️ 必审: 开")
      : "🛡️ 必审: 关";
  }
  if (typeof d.isolationMode === "string") {
    renderIsolationBtn(d.isolationMode, d.isolationSource);
  }
  if (d.system && typeof d.system.notifyEnabled === "boolean") {
    $("notifyBtn").setAttribute("aria-pressed", String(d.system.notifyEnabled));
    $("notifyBtn").textContent = d.system.notifyEnabled ? "🔔 通知: 开" : "🔕 通知: 关";
  }
  crew(d); ledger(d); messages(d); wire(d); side(d);
  $("boardPath").innerHTML = "Board file <code>" + esc(d.system.board) + "</code>";
  $("updated").textContent = "last activity " + rel(d.updatedAt) + " ago · refreshed " + clock(d.system.serverTime);
}

function crew(d) {
  const now = Date.now(), H = 3600e3;
  const buckets = (name) => { const b = new Array(30).fill(0); for (const e of d.activity) { if (e.by !== name) continue; const age = now - Date.parse(e.at); if (age < H) b[29 - Math.floor(age / 120e3)]++; } return b; };
  const order = { working: 0, waiting: 1, active: 2, stopped: 3, left: 4 };
  const agents = [...d.agents].sort((a, b) => order[a.presence] - order[b.presence] || a.name.localeCompare(b.name));
  $("crewNote").textContent = agents.filter((a) => a.presence === "working").length + " working · " + agents.filter((a) => a.presence === "waiting" || a.presence === "active").length + " ready · " + agents.filter((a) => a.presence === "stopped").length + " silent · " + agents.filter((a) => a.presence === "left").length + " left";
  $("crew").innerHTML = agents.map((a) => {
    const b = buckets(a.name), max = Math.max(1, ...b);
    const bars = b.map((n, i) => n ? '<rect x="' + (i * 128 / 30 + .5) + '" y="' + (24 - Math.max(2, n / max * 22)) + '" width="' + (128 / 30 - 1.5) + '" height="' + Math.max(2, n / max * 22) + '"/>' : "").join("");
    const job = a.task
      ? '<div class="t"><span class="mono">#' + a.task.id + "</span> " + esc(a.task.title) + '</div><div class="rule"><i style="width:' + a.task.progress + '%"></i></div><div class="d num">' + a.task.progress + "%" + (a.task.eta ? " · eta " + esc(a.task.eta) : "") + " · claimed " + rel(a.task.claimedAt) + " ago · last update " + rel(a.task.progressAt) + " ago</div>"
      : '<div class="d">' + esc(a.state) + (a.waitingUntil ? " · waiting in a call until " + clock(a.waitingUntil) : "") + "</div>";
    const overdue = a.task && !a.liveStreaming && Date.now() - Date.parse(a.task.progressAt || a.task.claimedAt) > 2 * HEARTBEAT;
    const extra = [
      a.lastAction ? 'last action <span class="mono">' + esc(a.lastAction.tool) + "</span> " + esc(a.lastAction.target) + " · " + rel(a.lastAction.at) + " ago" : "",
      overdue ? '<span class="owe">progress update overdue</span>' : "",
      a.owes.length ? '<span class="owe">owes a reply to ' + a.owes.map((n) => "#" + n).join(", ") + "</span>" : "",
      a.unread ? a.unread + " unread" : "",
    ].filter(Boolean).join(" · ");
    return '<div class="lane"><div class="who"><b><span class="sw" style="background:' + colorOf(a.name) + '"></span>' + esc(a.name) + '</b><span class="cap">' + esc(a.role) + (a.client ? " · " + esc(a.client) : "") + '</span></div><div class="state ' + a.presence + '">' + a.presence.toUpperCase() + '</div><div class="job">' + job + (extra ? '<div class="d">' + extra + "</div>" : "") + '</div><div class="strip" title="activity, last hour"><svg viewBox="0 0 128 26" preserveAspectRatio="none"><line x1="0" y1="25.5" x2="128" y2="25.5"/>' + bars + '</svg></div><div class="seen num" title="last seen">' + rel(a.lastSeen) + "</div></div>";
  }).join("") || '<div class="empty">Nobody has joined this board yet.</div>';
}

function ledger(d) {
  const rows = [...d.tasks].sort((a, b) => (a.status === "cancelled") - (b.status === "cancelled") || a.id - b.id);
  $("ledger").innerHTML = rows.map((x) => {
    const progress = x.status === "in_progress" ? '<div class="rule" style="margin-top:7px"><i style="width:' + x.progress + '%"></i></div><div class="tiny num">' + x.progress + "%" + (x.eta ? " · " + esc(x.eta) : "") + "</div>" : '<span class="tiny num">' + (x.status === "done" ? "100%" : x.status === "todo" && x.waitingOnDeps ? "waits on " + x.dependsOn.map((n) => "#" + n).join(", ") : "—") + "</span>";
    const revBadge = x.review ? ' <span class="tiny" style="color:var(--go)">✓ ' + esc(x.review.verdict) + "</span>" : "";
    const wt = x.worktree && x.worktree.branch ? x.worktree : null;
    const wtActive = Boolean(wt && !["merged", "removed", "cleaned"].includes(String(wt.status || "").toLowerCase()));
    const wtConflict = Boolean(wt && String(wt.status || "").toLowerCase() === "conflict");
    const wtBadge = wtActive
      ? ' <span class="tiny mono" style="color:' + (wtConflict ? "var(--stop)" : "var(--go)") + '" title="' + esc(wt.path || wt.branch) + '">🌿 ' + esc(wt.branch) + (wtConflict ? " ⚠ conflict" : wt.status === "handover" ? " (handover)" : "") + "</span>"
      : "";
    const handoverBadge = x.isHandover ? ' <span class="tiny" style="color:var(--signal);font-weight:600">🔄 待接力</span>' : "";
    let html = '<tr class="row ' + x.status + '" data-id="' + x.id + '"><td class="n num">#' + x.id + "</td><td>" + esc(x.title) + (x.priority === "high" ? ' <span class="tiny" style="color:var(--signal)">high</span>' : "") + revBadge + handoverBadge + wtBadge + (x.files.length ? '<div class="tiny">' + x.files.length + " file" + (x.files.length > 1 ? "s" : "") + " changed</div>" : "") + '</td><td class="w mono">' + (x.assignee ? '<span class="sw" style="background:' + colorOf(x.assignee) + '"></span>' + esc(x.assignee) : '<span class="tiny">open</span>') + '</td><td class="s"><span class="st ' + x.status + '">' + x.status.replace("_", " ") + '</span></td><td class="p">' + progress + '</td><td class="u num">' + rel(x.updatedAt) + "</td></tr>";
    if (open.has(x.id)) html += '<tr class="more"><td></td><td colspan="5"><dl class="detail">' +
      (x.handoffPrompt ? '<dt>Handover</dt><dd><div style="display:flex;gap:6px;flex-wrap:wrap;margin-bottom:4px"><button class="btn" type="button" data-task-act="launch_handoff" data-task-id="' + x.id + '">🚀 一键开干净新窗接力</button><button class="btn" type="button" data-task-act="copy_handoff" data-task-id="' + x.id + '">📋 复制接力提示词</button></div>' + (x.handover && x.handover.summary ? '<div class="tiny">' + esc(x.handover.summary) + "</div>" : "") + "</dd>" : "") +
      (x.description ? "<dt>Brief</dt><dd>" + esc(x.description) + "</dd>" : "") +
      "<dt>Created</dt><dd>" + rel(x.createdAt) + " ago by " + esc(x.createdBy) + (x.claimedAt ? " · claimed " + rel(x.claimedAt) + " ago" : "") + "</dd>" +
      (x.dependsOn.length ? "<dt>Depends on</dt><dd class=mono>" + x.dependsOn.map((n) => "#" + n).join(", ") + "</dd>" : "") +
      (wt ? "<dt>Worktree</dt><dd class=mono>🌿 " + esc(wt.branch) + (wt.status ? " [" + esc(wt.status) + "]" : "") + (wt.path ? " · " + esc(wt.path) : "") + (wt.lastCheckpointSha ? " · " + esc(String(wt.lastCheckpointSha).slice(0, 8)) : "") + "</dd>" : "") +
      (x.review ? "<dt>Review</dt><dd class=mono>" + esc(x.review.verdict) + " · ref=" + esc(x.review.ref) + (x.review.by ? " · by " + esc(x.review.by) : "") + "</dd>" : "") +
      (x.result ? "<dt>Result</dt><dd>" + esc(x.result) + "</dd>" : "") +
      (x.files.length ? "<dt>Files</dt><dd><ul>" + x.files.map((f) => "<li><code>" + esc(f) + "</code></li>").join("") + "</ul></dd>" : "") +
      (x.trail.length ? "<dt>Activity</dt><dd><ul>" + [...x.trail].reverse().slice(0, 15).map((t) => '<li><span class="tiny num">' + clock(t.at) + '</span> <span class="mono">' + esc(t.tool) + "</span> " + esc(t.target) + "</li>").join("") + "</ul></dd>" : "") +
      (x.notes.length ? "<dt>Notes</dt><dd><ul>" + x.notes.map((n) => "<li><span class=tiny>" + esc(n.by) + " · " + rel(n.at) + " ago</span><br>" + esc(n.text) + "</li>").join("") + "</ul></dd>" : "") +
      "</dl></td></tr>";
    return html;
  }).join("") || '<tr><td colspan="6" class="empty">No tasks on the board yet.</td></tr>';
}

// Conversations: each message with the replies to it nested underneath, newest activity first.
let convoWho = null, convoLimit = 20;
function messages(d) {
  const missingFor = (m) => { const want = m.to[0] === "all" ? d.agents.map((a) => a.name).filter((n) => n !== m.from) : m.to; return want.filter((n) => !m.repliedBy.includes(n)); };
  const byId = new Map(d.messages.map((m) => [m.id, m]));
  const threads = new Map();
  for (const m of [...d.messages].reverse()) {
    let root = m.id; // follow reply-to-a-reply chains back to the message that started it
    for (let r = m, hops = 0; r.replyTo && byId.has(r.replyTo) && hops < 50; hops++) root = (r = byId.get(r.replyTo)).id;
    if (!threads.has(root)) threads.set(root, { root: byId.get(root) || m, replies: [], lastAt: m.at, people: new Set() });
    const t = threads.get(root);
    if (m.id !== root) t.replies.push(m);
    t.lastAt = m.at > t.lastAt ? m.at : t.lastAt;
    t.people.add(m.from); m.to.forEach((n) => t.people.add(n));
  }
  let list = [...threads.values()].sort((a, b) => (a.lastAt < b.lastAt ? 1 : -1));
  const names = [...new Set(d.messages.flatMap((m) => [m.from, ...m.to]))].filter((n) => n !== "all");
  if (convoWho) list = list.filter((t) => t.people.has(convoWho) || t.people.has("all"));
  const waiting = d.messages.filter((m) => m.needsReply && !m.replyTo && missingFor(m).length).length;
  $("msgNote").textContent = threads.size + " conversations · " + d.messages.length + " messages · " + waiting + " awaiting a reply";
  $("convoWho").innerHTML = '<button class="chip cap" data-w="" aria-pressed="' + !convoWho + '">everyone</button>' + names.map((n) => '<button class="chip mono" data-w="' + esc(n) + '" aria-pressed="' + (convoWho === n) + '"><span class="sw" style="background:' + colorOf(n) + '"></span>' + esc(n) + "</button>").join("");
  const bubble = (m, reply) => {
    let tag;
    if (reply) tag = '<span class="tag re">reply to #' + m.replyTo + "</span>";
    else if (!m.needsReply) tag = '<span class="tag fyi">notice</span>';
    else { const missing = missingFor(m); tag = missing.length ? '<span class="tag await">awaiting ' + esc(missing.join(", ")) + "</span>" : '<span class="tag ok">answered</span>'; }
    return '<div class="msg' + (reply ? " reply" : "") + (openMsgs.has(m.id) ? " open" : "") + '" data-m="' + m.id + '"><div class="h"><span class="num tiny">#' + m.id + '</span> <b style="color:' + colorOf(m.from) + '">' + esc(m.from) + "</b> → " + esc(m.to.join(", ")) + '</div><div class="tiny num">' + clock(m.at) + "</div>" + tag + '<div class="c">' + esc(m.content) + "</div></div>";
  };
  $("messages").innerHTML = list.slice(0, convoLimit).map((t) => '<div class="thread">' + bubble(t.root, false) + t.replies.map((r) => bubble(r, true)).join("") + "</div>").join("") +
    (list.length > convoLimit ? '<button class="btn cap" id="more" style="margin-top:12px">Show ' + Math.min(20, list.length - convoLimit) + " more of " + (list.length - convoLimit) + "</button>" : "") ||
    '<div class="empty">No conversations yet.</div>';
}

function wire(d) {
  const names = [...new Set(d.activity.map((e) => e.by))];
  $("kinds").innerHTML = Object.keys(KINDS).map((k) => '<button class="chip cap" data-k="' + k + '" aria-pressed="' + (kind === k) + '">' + k + "</button>").join("");
  $("people").innerHTML = names.map((n) => '<button class="chip mono" data-p="' + esc(n) + '" aria-pressed="' + people.has(n) + '"><span class="sw" style="background:' + colorOf(n) + '"></span>' + esc(n) + "</button>").join("");
  $("kinds").onclick = (e) => { const k = e.target.closest("[data-k]"); if (k) { kind = k.dataset.k; wire(last); } };
  $("people").onclick = (e) => { const p = e.target.closest("[data-p]"); if (p) { people.has(p.dataset.p) ? people.delete(p.dataset.p) : people.add(p.dataset.p); wire(last); } };
  const list = d.activity.filter((e) => KINDS[kind](e.type) && (!people.size || people.has(e.by)));
  $("wireNote").textContent = list.length + " of " + d.activity.length + " events · " + d.seq.event + " total";
  $("wire").innerHTML = list.map((e) => { const fresh = !first && !seen.has(e.id); return '<li' + (fresh ? ' class="fresh"' : "") + '><time>' + clock(e.at) + '</time><span class="g">' + (GLYPH[e.type] || "·") + '</span><span><span class="by" style="color:' + colorOf(e.by) + '">' + esc(e.by) + "</span> " + esc(e.text.startsWith(e.by + " ") ? e.text.slice(e.by.length + 1) : e.text) + "</span></li>"; }).join("") || '<li><span></span><span></span><span class="empty">Nothing yet.</span></li>';
  for (const e of d.activity) seen.add(e.id);
}

function side(d) {
  $("lockNote").textContent = d.locks.length ? d.locks.length + " held" : "";
  $("locks").innerHTML = d.locks.map((l) => '<div class="lock"><code>' + esc(l.path) + '</code><div class="tiny"><span class="sw" style="background:' + colorOf(l.by) + '"></span>' + esc(l.by) + (l.taskId ? " · for #" + l.taskId : "") + " · held " + rel(l.at) + "</div></div>").join("") || '<div class="empty">No files locked.</div>';
  $("notes").innerHTML = d.notes.map((n) => '<details class="note"><summary>' + esc(n.key) + ' <span class="tiny">· ' + esc(n.by) + " · " + rel(n.at) + " ago</span></summary><pre>" + esc(n.value) + "</pre></details>").join("") || '<div class="empty">No shared notes.</div>';
  const s = d.system, up = s.update;
  const rows = [
    ["board revision", d.rev], ["workspace isolation", (d.isolationMode || "worktree") + (d.isolationSource ? " (" + d.isolationSource + ")" : "")], ["events / messages / tasks", d.seq.event + " / " + d.seq.message + " / " + d.seq.task],
    ["archived rounds", d.archivedRounds], ["agents waiting in a call", d.agents.filter((a) => a.waitingUntil).length],
    ["replies owed", d.agents.reduce((n, a) => n + a.owes.length, 0)], ["unread messages", d.agents.reduce((n, a) => n + a.unread, 0)],
    ["swarm-mcp", up ? (up.behind ? up.behind + " update(s) available" : "up to date") + " · checked " + rel(up.checkedAt) + " ago" : "not checked yet"],
  ];
  $("engine").innerHTML = rows.map(([k, v]) => "<dt>" + k + "</dt><dd>" + esc(v) + "</dd>").join("");
  const hooks = Object.entries(s.hooks || {});
  const hookHtml = '<div class="cap" style="margin:8px 0 2px">Hooks actually running</div><dl class="kv">' +
    (hooks.length ? hooks.map(([app, h]) => "<dt>" + esc(app) + "</dt><dd>" + Object.keys(h.kinds).join(", ") + " · " + rel(h.lastAt) + " ago" + (h.hasSession ? "" : " · no conversation id!") + "</dd>").join("") : "<dt>none yet</dt><dd>no app has run a swarm hook</dd>") +
    '</dl><div class="tiny" style="margin-bottom:8px">An app missing here doesn\'t run the hooks: its busy agents only get messages at their next swarm call.</div>';
  const clients = Object.entries(s.clients);
  $("clients").innerHTML = hookHtml + (clients.length ? '<div class="cap" style="margin:8px 0 2px">Learned wait per app</div><dl class="kv">' + clients.map(([name, c]) => "<dt>" + esc(name) + "</dt><dd>" + (c.normal || 45) + "s" + (c.limit ? " · cap " + c.limit + "s" : "") + (c.lastCancel ? " · cancelled at " + c.lastCancel + "s" : "") + "</dd>").join("") + "</dl>" : "");
}

loadBoards(); load();
setInterval(load, 2000); setInterval(loadBoards, 5000);
setInterval(() => { if (last && !paused) { $("updated").textContent = "last activity " + rel(last.updatedAt) + " ago · refreshed " + clock(last.system.serverTime); } }, 1000);

// ---- AI Supervisor Panel ----
let supervisorState = null;

function setSupervisorMsg(text, cls) {
  const el = $("supervisorMsg");
  if (!text) { el.hidden = true; el.textContent = ""; return; }
  el.hidden = false;
  el.className = "supervisor-msg" + (cls ? " " + cls : "");
  el.textContent = text;
}

function renderSupervisor(b) {
  if (!b || !b.ok) return;
  supervisorState = b;
  const pill = $("supervisorPill");
  const toggleBtn = $("supervisorToggleBtn");
  toggleBtn.textContent = b.enabled ? "⏸ 暂停调度" : "▶ 启用调度";
  if (!b.enabled) {
    pill.className = "supervisor-pill off";
    pill.textContent = "已暂停（仅观测）";
  } else if (!b.bridge.connected) {
    pill.className = "supervisor-pill warn";
    pill.textContent = "AX 桥接未连接";
  } else if (!b.bridge.authorized) {
    pill.className = "supervisor-pill warn";
    pill.textContent = "等待辅助功能授权";
  } else {
    pill.className = "supervisor-pill on";
    pill.textContent = "自动调度中 · AX Bridge 在线";
  }

  const aiLabel = b.config.llmEnabled && b.config.llmConfigured
    ? "AI: " + (b.config.llmModel || "Relay")
    : "AI: 仅本地规则";
  const realStream = b.slots?.sidebarStreaming;
  const boardInProg = b.slots?.boardInProgress ?? b.slots?.globalActive ?? 0;
  const slotLabel = typeof realStream === "number"
    ? "Gemini实跑 " + realStream + " · 看板占槽 " + boardInProg + "/" + (b.slots?.maxGlobal ?? 6)
    : "全局槽位 " + (b.slots?.globalActive ?? 0) + "/" + (b.slots?.maxGlobal ?? 6);
  const scanLabel = b.lastScanAt ? "上次巡检 " + rel(b.lastScanAt) + " 前" : "待巡检";
  const errLabel = b.lastError ? " · 异常: " + b.lastError : "";
  $("supervisorMeta").textContent = aiLabel + " · " + slotLabel + " · " + scanLabel + errLabel;

  const bList = Array.isArray(b.boards) ? b.boards : [];
  const curBoardInfo = bList.find((x) => x.swarm === board.swarm && (x.project || null) === (board.project || null));
  const curManaged = curBoardInfo ? curBoardInfo.managed !== false : true;
  const boardBtn = $("supervisorBoardToggleBtn");
  boardBtn.setAttribute("aria-pressed", String(curManaged));
  boardBtn.textContent = curManaged ? "🤖 本看板: 自动调度" : "👁 本看板: 仅观测";

  const conflicts = Array.isArray(b.conflicts) ? b.conflicts : [];
  const confEl = $("supervisorConflicts");
  confEl.hidden = !conflicts.length;
  if (conflicts.length) {
    confEl.textContent = "⚠ 跨看板文件锁冲突 (" + conflicts.length + "): " + conflicts.slice(0, 3).map((c) => c.file + " [" + (c.holders || []).join(" vs ") + "]").join("；");
  }

  const cards = Array.isArray(b.cards) ? b.cards : [];
  const cardsEl = $("supervisorCards");
  cardsEl.hidden = !cards.length;
  cardsEl.innerHTML = cards.map((c) => {
    const btns = (c.actions || []).map((a) =>
      '<button class="btn" data-card="' + esc(c.id) + '" data-act="' + esc(a.id) + '" type="button">' + esc(a.label) + "</button>"
    ).join("");
    return '<div class="bcard ' + esc(c.severity || "warn") + '">' +
      '<div class="bcard-h"><b>' + esc(c.title) + '</b><span class="tiny mono">' + esc(c.swarm || "") + (c.taskId ? " #" + c.taskId : "") + " · " + rel(c.updatedAt) + " 前</span></div>" +
      '<div class="bcard-p">' + esc(c.summary) + (c.recommendation ? " — " + esc(c.recommendation) : "") + "</div>" +
      '<div class="bcard-btns">' + btns + "</div></div>";
  }).join("");

  const tl = Array.isArray(b.timeline) ? b.timeline : [];
  $("supervisorDetailsSum").textContent = "全仓看板调度概览 (" + bList.length + ") · 决策时间线 (" + tl.length + ")" + (cards.length ? " · 待确认 " + cards.length : "");
  const CLOSEOUT_LABELS = {
    ready: "待唤醒终验",
    waiting_idle_grace: "即将唤醒终验",
    manager_cap_reached: "终验达上限",
    manager_wakeup_cooldown: "终验冷却中(15m)",
    manager_recently_active: "终验验收中",
    waiting_peer_board: "等前置看板",
    pending_launch_in_flight: "新窗启动中",
    sidebar_agent_streaming: "对话运行中",
    historical_stale_board: "历史已忽略",
    temp_or_demo_project: "演示目录跳过",
    unstarted_board: "待启动（0 Worker）",
    unmanaged: "仅观测(已暂停自动调度)",
    empty_board: "空看板",
  };
  $("supervisorBoards").innerHTML = bList.map((x) => {
    const tag = x.finished
      ? "已结项"
      : CLOSEOUT_LABELS[x.closeoutStatus] || (x.inProgress ? "运行中 " + x.inProgress : x.runnable ? "待领 " + x.runnable : "空闲");
    return '<li><span><b class="mono">' + esc(x.swarm) + "</b> " + x.percent + "% (" + x.done + "/" + x.total + ")" + (x.review ? " · rev " + x.review : "") + (x.blocked ? " · blk " + x.blocked : "") + '</span><span class="t mono">' + esc(tag) + " · mgr " + x.managerWakeups + "/" + x.maxManagerWakeups + "</span></li>";
  }).join("") || '<li><span class="tiny">暂无看板</span></li>';

  $("supervisorTimeline").innerHTML = tl.slice(0, 15).map((ev) =>
    '<li><span><b class="mono">' + esc(ev.swarm || ev.kind) + "</b> " + esc(ev.summary) + '</span><span class="t num">' + clock(ev.at) + "</span></li>"
  ).join("") || '<li><span class="tiny">暂无自动处置记录</span></li>';
}

async function loadSupervisor() {
  if (paused) return;
  try {
    const r = await fetch("/api/supervisor/state", { cache: "no-store" });
    if (r.ok) renderSupervisor(await r.json());
  } catch {}
}

$("supervisorBoardToggleBtn").onclick = async () => {
  const curManaged = $("supervisorBoardToggleBtn").getAttribute("aria-pressed") === "true";
  try {
    const r = await fetch("/api/supervisor/board-toggle", {
      method: "POST",
      headers: { "content-type": "application/json", "x-swarm-token": CSRF },
      body: JSON.stringify({ swarm: board.swarm, project: board.project, managed: !curManaged }),
    });
    const d = await r.json();
    if (d.ok && d.state) {
      renderSupervisor(d.state);
      setSupervisorMsg(d.managed ? "已开启当前看板「" + board.swarm + "」自动调度。" : "已将当前看板「" + board.swarm + "」设为仅观测。", "ok");
    } else if (r.status === 403) {
      setSupervisorMsg("看板刚重启更新，请按 ⌘R 刷新页面后再试。", "err");
    }
  } catch (e) { setSupervisorMsg("切换调度状态失败: " + e.message, "err"); }
};

$("supervisorToggleBtn").onclick = async () => {
  const next = !(supervisorState && supervisorState.enabled);
  try {
    const r = await fetch("/api/supervisor/toggle", {
      method: "POST",
      headers: { "content-type": "application/json", "x-swarm-token": CSRF },
      body: JSON.stringify({ enabled: next }),
    });
    const d = await r.json();
    if (d.ok && d.state) {
      renderSupervisor(d.state);
      setSupervisorMsg(next ? "已开启 Supervisor 自动调度。" : "已暂停 Supervisor，交回 GeminiAXBridge 本地接管。", "ok");
    } else if (r.status === 403) {
      setSupervisorMsg("看板刚重启更新，请按 ⌘R 刷新页面后再试。", "err");
    }
  } catch (e) { setSupervisorMsg("切换失败: " + e.message, "err"); }
};

$("supervisorScanBtn").onclick = async () => {
  const btn = $("supervisorScanBtn");
  btn.disabled = true;
  setSupervisorMsg("正在全仓巡检所有看板、侧边栏与终验条件…", "");
  try {
    const r = await fetch("/api/supervisor/scan", {
      method: "POST",
      headers: { "content-type": "application/json", "x-swarm-token": CSRF },
      body: JSON.stringify({}),
    });
    const d = await r.json();
    if (d.state) renderSupervisor(d.state);
    if (r.status === 403) setSupervisorMsg("看板刚重启更新，请按 ⌘R 刷新页面后再试。", "err");
    else if (d.skipped) setSupervisorMsg("巡检完成（状态: " + d.skipped + "）", "");
    else setSupervisorMsg(d.acted ? "巡检完成并已执行 1 项自动化推进（见时间线）。" : "巡检完成：所有在跑任务与看板正常，无需干预。", "ok");
  } catch (e) { setSupervisorMsg("巡检失败: " + e.message, "err"); }
  finally { btn.disabled = false; }
};

$("supervisorWakeMgrBtn").onclick = async () => {
  const btn = $("supervisorWakeMgrBtn");
  btn.disabled = true;
  setSupervisorMsg("正在为看板「" + board.swarm + "」生成阶段简报并拉起干净终验 Manager 窗口（约 3~5 秒）…", "");
  try {
    const r = await fetch("/api/supervisor/wake-manager", {
      method: "POST",
      headers: { "content-type": "application/json", "x-swarm-token": CSRF },
      body: JSON.stringify({ swarm: board.swarm, project: board.project }),
    });
    const d = await r.json();
    if (d.state) renderSupervisor(d.state);
    if (d.ok) setSupervisorMsg("已拉起终验 Manager「" + (d.managerName || "mgr") + "」执行最后核查与结项！", "ok");
    else if (r.status === 403) setSupervisorMsg("看板刚重启更新，请按 ⌘R 刷新页面后再试。", "err");
    else setSupervisorMsg("唤醒失败: " + (d.message || d.error || d.code || "未知错误"), "err");
  } catch (e) { setSupervisorMsg("请求失败: " + e.message, "err"); }
  finally { btn.disabled = false; }
};

$("supervisorCards").onclick = async (e) => {
  const btn = e.target.closest("button[data-card]");
  if (!btn) return;
  if (btn.dataset.act === "copy_prompt") {
    const cards = (supervisorState && Array.isArray(supervisorState.cards)) ? supervisorState.cards : [];
    const card = cards.find((c) => c.id === btn.dataset.card);
    if (card && card.copyPrompt) {
      const ok = await copyPlainText(card.copyPrompt);
      setSupervisorMsg(ok ? "已复制完整干净新窗交接提示词到剪贴板！" : "复制失败，请手动复制卡片说明。", ok ? "ok" : "err");
    } else {
      setSupervisorMsg("该卡片暂未附带交接提示词。", "err");
    }
    return;
  }
  btn.disabled = true;
  try {
    const r = await fetch("/api/supervisor/action", {
      method: "POST",
      headers: { "content-type": "application/json", "x-swarm-token": CSRF },
      body: JSON.stringify({ cardId: btn.dataset.card, action: btn.dataset.act }),
    });
    const d = await r.json();
    if (d.state) renderSupervisor(d.state);
    setSupervisorMsg(d.ok ? "操作已执行。" : "执行失败: " + (d.error || d.message || "未知错误"), d.ok ? "ok" : "err");
  } catch (err) { setSupervisorMsg("操作执行异常: " + err.message, "err"); }
  finally { btn.disabled = false; }
};

let geminiInstancesState = { instances: [], savedTarget: null, resolved: null };
let prevGeminiSelHtml = "";
let prevGeminiSelVal = "";

function formatGeminiInstanceLabel(inst) {
  const name = inst.appName || inst.localizedName || "Gemini";
  const parts = [name + " (PID " + inst.pid + ")"];
  if (inst.frontmost) parts.push("前台");
  if (inst.openTitle) parts.push(inst.openTitle.slice(0, 18));
  return parts.join(" · ");
}

function getSelectedTargetGeminiPayload() {
  const sel = $("targetGeminiSel");
  if (!sel) return undefined;
  const val = sel.value;
  if (!val || val === "auto") return null;
  if (val === "missing") return geminiInstancesState.savedTarget || null;
  const pidNum = Number(val);
  const inst = (geminiInstancesState.instances || []).find((x) => Number(x.pid) === pidNum);
  if (inst) {
    return {
      pid: Number(inst.pid),
      bundleId: inst.bundleId || null,
      bundlePath: inst.bundlePath || null,
      appName: inst.appName || null,
      localizedName: inst.localizedName || null,
    };
  }
  return undefined;
}

function renderTargetGeminiSelector(data) {
  const sel = $("targetGeminiSel");
  if (!sel || !data) return;
  geminiInstancesState = data;
  const instances = Array.isArray(data.instances) ? data.instances : [];
  const saved = data.savedTarget || null;
  const resolved = data.resolved || null;

  const autoLabel = instances.length === 0
    ? "🎯 Gemini: 未检测到运行中"
    : instances.length === 1
      ? "🎯 " + formatGeminiInstanceLabel(instances[0])
      : "🎯 Gemini: 自动 (共 " + instances.length + " 个实例)";
  const opts = ['<option value="auto">' + esc(autoLabel) + "</option>"];
  for (const inst of instances) {
    opts.push('<option value="' + esc(String(inst.pid)) + '">' + esc("🎯 " + formatGeminiInstanceLabel(inst)) + "</option>");
  }
  let targetVal = "auto";
  if (saved) {
    if (resolved && !resolved.missing && resolved.targetPid) {
      targetVal = String(resolved.targetPid);
    } else {
      const missName = saved.appName || saved.bundleId || "Gemini";
      const missPid = saved.pid ? " (PID " + saved.pid + ")" : "";
      opts.push('<option value="missing">' + esc("⚠ 已离线: " + missName + missPid) + "</option>");
      targetVal = "missing";
    }
  }
  const html = opts.join("");
  if (html !== prevGeminiSelHtml || targetVal !== prevGeminiSelVal) {
    sel.innerHTML = html;
    sel.value = targetVal;
    prevGeminiSelHtml = html;
    prevGeminiSelVal = targetVal;
  }
}

async function loadGeminiInstances() {
  if (paused) return;
  try {
    const q = new URLSearchParams({ swarm: board.swarm });
    if (board.project) q.set("project", board.project);
    const r = await fetch("/api/gemini-instances?" + q, { cache: "no-store" });
    if (r.ok) renderTargetGeminiSelector(await r.json());
  } catch {}
}

$("targetGeminiSel").onchange = async () => {
  const sel = $("targetGeminiSel");
  const st = $("launchStatus");
  if (sel.value === "missing") return;
  const payload = getSelectedTargetGeminiPayload();
  sel.disabled = true;
  try {
    const r = await fetch("/api/board/target-gemini", {
      method: "POST",
      headers: { "content-type": "application/json", "x-swarm-token": CSRF },
      body: JSON.stringify({ swarm: board.swarm, project: board.project, targetGemini: payload ?? null }),
    });
    const d = await r.json();
    if (r.ok && d.ok) {
      renderTargetGeminiSelector({ instances: d.instances || [], savedTarget: d.targetGemini, resolved: d.resolved });
      if (st) {
        st.hidden = false;
        st.className = "status ok";
        st.textContent = d.targetGemini
          ? "已将当前看板「" + board.swarm + "」绑定到 " + (d.targetGemini.appName || "Gemini") + " (PID " + (d.resolved?.targetPid || d.targetGemini.pid || "?") + ")，本波与后续自动调度都会精准在该窗口执行。"
          : "已将当前看板「" + board.swarm + "」恢复为自动选择 Gemini 实例。";
      }
      loadSupervisor();
    } else if (r.status === 403 && st) {
      st.hidden = false; st.className = "status err";
      st.textContent = "看板服务刚更新重启，请按 ⌘R 刷新页面后再试。";
    }
  } catch {} finally { sel.disabled = false; }
};

loadSupervisor();
loadGeminiInstances();
setInterval(loadSupervisor, 5000);
setInterval(loadGeminiInstances, 5000);
window.addEventListener("focus", loadGeminiInstances);
</script>
</body>
</html>`;
