// Board eligibility, concurrency/slot accounting, lock conflict detection, and closeout readiness policy.

import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { normalizeWorkerName } from "../launcher.js";
import { swarmNamePrefix } from "../launch_cli.js";
import {
  matchSidebarForAssignee,
  sidebarHasStreamingForBoard,
  sidebarTitleMatchesBoard,
} from "./sidebar_matcher.js";

export function effectiveBoardRespawnCap(state, baseCap = 16) {
  const base = Math.max(1, Number(baseCap) || 16);
  const liveTasks = (state?.tasks || []).filter((t) => t.status !== "cancelled").length;
  // Large multi-wave boards (e.g. 20-30 tasks) legitimately need more than 16 total window launches.
  return Math.min(80, Math.max(base, Math.ceil(liveTasks * 1.5)));
}

export function readGitBrief(projectDir, mode = "status") {
  if (!projectDir || !fs.existsSync(projectDir)) return "";
  try {
    const args = mode === "stat" ? ["diff", "--stat"] : ["status", "--short"];
    const out = execFileSync("git", args, {
      cwd: projectDir,
      encoding: "utf8",
      timeout: 2500,
      stdio: ["ignore", "pipe", "ignore"],
    });
    const lines = out.trim().split("\n").filter(Boolean);
    return lines.slice(0, 12).join("\n");
  } catch {
    return "";
  }
}

export function countWorkerRunnable(state) {
  const tasks = state?.tasks || [];
  return tasks.filter((t) => {
    if (t.status !== "todo") return false;
    const a = String(t.assignee || "").trim().toLowerCase();
    if (a === "manager") return false;
    return (t.dependsOn || []).every((id) => {
      const dep = tasks.find((x) => x.id === id);
      return dep?.status === "done" || dep?.status === "cancelled";
    });
  }).length;
}

export function lastBoardActivityMs(state) {
  let latest = 0;
  const push = (iso) => {
    const ms = Date.parse(iso || "");
    if (Number.isFinite(ms) && ms > latest) latest = ms;
  };
  push(state?.createdAt);
  const events = state?.events || [];
  if (events.length) push(events[events.length - 1]?.at);
  for (const t of state?.tasks || []) {
    push(t?.updatedAt);
    push(t?.progressAt);
    push(t?.claimedAt);
  }
  for (const a of Object.values(state?.agents || {})) {
    push(a?.lastSeen);
  }
  return latest;
}

export function isTempOrDemoProject(projectPath) {
  const p = String(projectPath || "").trim();
  if (!p) return false;
  return (
    p === "/tmp" ||
    p.startsWith("/tmp/") ||
    p === "/private/tmp" ||
    p.startsWith("/private/tmp/") ||
    p.startsWith("/var/folders/") ||
    p.startsWith("/private/var/folders/")
  );
}

export function getKnownWorkers(state) {
  const set = new Set();
  for (const [k, a] of Object.entries(state?.agents || {})) {
    const role = String(a?.role || "").toLowerCase();
    const name = String(a?.name || k || "").trim().toLowerCase();
    if (name && role !== "manager" && name !== "manager") set.add(name);
  }
  for (const t of state?.tasks || []) {
    // Only count tasks that have actually started/progressed; NEVER treat a manager's pre-assigned todo task as a started worker!
    if (t?.status === "todo" || t?.status === "cancelled") continue;
    const a = String(t?.assignee || "").trim().toLowerCase();
    if (a && a !== "manager") set.add(a);
  }
  return set;
}

export function isEligibleAutoBoard(state, { nowMs = Date.now(), maxBoardAgeHours = 6, ignoreTempProjects = true } = {}) {
  if (!state || state.finishedAt) return { ok: false, reason: "already_finished" };
  if (ignoreTempProjects && isTempOrDemoProject(state.project)) {
    return { ok: false, reason: "temp_or_demo_project" };
  }
  const live = (state.tasks || []).filter((t) => t.status !== "cancelled");
  if (!live.length) return { ok: false, reason: "empty_board" };
  const knownWorkers = getKnownWorkers(state);
  if (knownWorkers.size === 0) return { ok: false, reason: "unstarted_board" };
  const lastAct = lastBoardActivityMs(state);
  if (maxBoardAgeHours > 0 && lastAct > 0 && nowMs - lastAct > maxBoardAgeHours * 3600_000) {
    return { ok: false, reason: "historical_stale_board" };
  }
  return { ok: true, reason: "eligible", knownWorkers };
}

function escapeRegExp(s) {
  return String(s).replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

export function nextFreshWorkerName(
  state,
  { role = "worker", swarm = null, reservedNames = [], sidebarEntries = [], ops = null } = {},
) {
  const rawSwarm = String(swarm ?? state?.swarm ?? "default").trim() || "default";
  const cleanRole = String(role || "worker").trim().toLowerCase() || "worker";
  const prefix = cleanRole === "manager"
    ? `${rawSwarm.replace(/\s+/g, "-")}-mgr-`
    : swarmNamePrefix(rawSwarm, cleanRole);
  const prefixLow = normalizeWorkerName(prefix);
  const prefixRe = new RegExp(`(?:^|[^a-z0-9_-])${escapeRegExp(prefixLow)}(\\d+)(?=$|[^a-z0-9])`, "gi");
  let maxIdx = 0;

  const scan = (raw) => {
    const rawLow = String(raw || "").trim().toLowerCase();
    if (!rawLow) return;
    const clean = normalizeWorkerName(rawLow);
    if (clean.startsWith(prefixLow)) {
      const suffix = clean.slice(prefixLow.length);
      if (/^\d+$/.test(suffix)) {
        const n = Number(suffix);
        if (n > maxIdx) maxIdx = n;
        return;
      }
    }
    prefixRe.lastIndex = 0;
    let m;
    while ((m = prefixRe.exec(rawLow)) !== null) {
      const n = Number(m[1]);
      if (Number.isFinite(n) && n > maxIdx) maxIdx = n;
    }
  };

  for (const [k, a] of Object.entries(state?.agents || {})) {
    scan(k);
    if (a?.name) scan(a.name);
  }
  for (const t of state?.tasks || []) {
    if (t?.assignee) scan(t.assignee);
    for (const note of t?.notes || []) {
      if (note?.by) scan(note.by);
    }
  }
  for (const r of reservedNames || []) scan(r);
  for (const e of sidebarEntries || []) scan(e?.title || "");
  if (ops && typeof ops === "object") {
    for (const n of ops.spawnedNames || []) scan(n);
    for (const n of ops.managerNames || []) scan(n);
    for (const n of Object.keys(ops.conversationIdByAgent || {})) scan(n);
  }

  return `${prefix}${maxIdx + 1}`;
}

function inferPendingLaunchRole(entry) {
  const explicit = String(entry?.role || "").trim().toLowerCase();
  if (explicit) return explicit;
  const nameLow = normalizeWorkerName(entry?.name);
  if (/(?:-mgr(?:-\d+)?$|\bmanager\b)/i.test(nameLow)) return "manager";
  return "worker";
}

export function activePendingLaunches(ops, state, nowMs = Date.now(), ttlMs = 95_000, opts = {}) {
  const list = Array.isArray(ops?.pendingLaunches) ? ops.pendingLaunches : [];
  if (!list.length || state?.finishedAt) return [];
  const wantRole = opts?.role ? String(opts.role).trim().toLowerCase() : null;
  const sidebarEntries = Array.isArray(opts?.sidebarEntries) ? opts.sidebarEntries : null;
  const sidebarPartial = Boolean(opts?.sidebarPartial);
  const maxLiveTtlMs = Math.max(ttlMs, Number(opts?.maxLiveTtlMs ?? 30 * 60_000) || 30 * 60_000);
  const convMap = ops?.conversationIdByAgent || {};

  // Drop a pending launch once the agent has actually claimed, completed, blocked, or submitted a task in state.tasks.
  // Do NOT drop it prematurely merely because the agent ran `swarmctl join` (which sets state.agents[name]) before `claim`!
  const taskClaimedOrDoneAssignees = new Set();
  for (const t of state?.tasks || []) {
    if (!t?.assignee || t.status === "cancelled" || t.status === "todo") continue;
    const normA = normalizeWorkerName(t.assignee);
    if (normA) taskClaimedOrDoneAssignees.add(normA);
  }

  return list.filter((p) => {
    if (!p?.name || typeof p.at !== "number") return false;
    if (p.failed === true || p.status === "failed" || p.status === "error") return false;
    if (wantRole && inferPendingLaunchRole(p) !== wantRole) return false;
    const norm = normalizeWorkerName(p.name);
    if (taskClaimedOrDoneAssignees.has(norm)) return false;

    const age = nowMs - p.at;
    if (age <= ttlMs) return true;
    if (!sidebarEntries || age > maxLiveTtlMs) return false;

    // Past initial boot window: keep active if its Gemini chat is still streaming or waiting on human approval (flagged)!
    const directId = p.conversationId || convMap[p.name] || convMap[norm];
    let entry = directId ? sidebarEntries.find((e) => e?.id === directId) || null : null;
    if (!entry) {
      entry = matchSidebarForAssignee(sidebarEntries, p.name, convMap)?.entry || null;
    }
    if (entry) {
      return Boolean(entry.is_in_progress || entry.is_flagged);
    }
    return sidebarPartial && age <= 10 * 60_000;
  });
}

export function inspectBoardPendingWorkers(
  ops,
  state,
  sidebarEntries = null,
  nowMs = Date.now(),
  opts = {},
) {
  const ttlMs = Number(opts?.ttlMs ?? 120_000);
  const hasSidebar = Array.isArray(sidebarEntries);
  const baseList = activePendingLaunches(ops, state, nowMs, ttlMs, {
    role: "worker",
    sidebarEntries: hasSidebar ? sidebarEntries : null,
    sidebarPartial: Boolean(opts?.sidebarPartial),
    maxLiveTtlMs: opts?.maxLiveTtlMs ?? 30 * 60_000,
  }).filter((p) => !p.role || p.role === "worker");

  const activeNames = new Set(baseList.map((p) => normalizeWorkerName(p.name)).filter(Boolean));
  const convMap = ops?.conversationIdByAgent || {};
  const claimedSet = new Set();
  for (const t of state?.tasks || []) {
    if (!t?.assignee || t.status === "cancelled" || t.status === "todo") continue;
    const norm = normalizeWorkerName(t.assignee);
    if (norm) claimedSet.add(norm);
  }
  const joinedSet = new Set(Object.keys(state?.agents || {}).map((k) => normalizeWorkerName(k)).filter(Boolean));

  const extraLive = [];
  if (hasSidebar && !state?.finishedAt) {
    for (const rawName of ops?.spawnedNames || []) {
      const name = String(rawName || "").trim();
      const norm = normalizeWorkerName(name);
      if (!norm || activeNames.has(norm) || claimedSet.has(norm) || joinedSet.has(norm)) continue;
      if (inferPendingLaunchRole({ name }) !== "worker") continue;
      const cid = convMap[name] || convMap[norm];
      if (!cid) continue;
      const entry = sidebarEntries.find((e) => e?.id === cid);
      if (entry && (entry.is_in_progress || entry.is_flagged)) {
        activeNames.add(norm);
        extraLive.push({ name, conversationId: cid, role: "worker", fromSpawnedLedger: true });
      }
    }
  }

  const activeWorkers = [...baseList, ...extraLive];
  const flaggedWorkers = [];
  if (hasSidebar) {
    for (const w of activeWorkers) {
      const cid = w.conversationId || convMap[w.name] || convMap[normalizeWorkerName(w.name)];
      const entry = (cid ? sidebarEntries.find((e) => e?.id === cid) : null)
        || matchSidebarForAssignee(sidebarEntries, w.name, convMap)?.entry
        || null;
      if (entry?.is_flagged) {
        flaggedWorkers.push({ name: w.name, conversationId: entry.id || cid || null, title: entry.title || "" });
      }
    }
  }

  return {
    activeWorkers,
    activeNames,
    count: activeWorkers.length,
    flaggedWorkers,
    hasFlaggedWait: flaggedWorkers.length > 0,
  };
}

export function countGlobalActiveWorkers(
  loadedBoards,
  {
    isManagedFn = null,
    readBoardOpsFn = null,
    sidebarEntriesForBoardFn = null,
    nowMs = Date.now(),
    maxBoardAgeHours = 6,
    ignoreTempProjects = true,
  } = {},
) {
  let total = 0;
  for (const item of loadedBoards || []) {
    const state = item?.state || item;
    if (!state || state.finishedAt) continue;
    const proj = state.project || null;
    const sw = state.swarm || "default";
    if (typeof isManagedFn === "function" && !isManagedFn(proj, sw)) continue;

    const elig = isEligibleAutoBoard(state, { nowMs, maxBoardAgeHours, ignoreTempProjects });
    const ops = item?.ops || (typeof readBoardOpsFn === "function" ? readBoardOpsFn(proj, sw) : null);
    let pendingWorkerCount = 0;
    if (ops) {
      if (typeof sidebarEntriesForBoardFn === "function") {
        const sbInfo = sidebarEntriesForBoardFn(proj, sw, ops);
        const sbList = Array.isArray(sbInfo) ? sbInfo : sbInfo?.entries;
        const sbPartial = Array.isArray(sbInfo) ? false : Boolean(sbInfo?.partial);
        pendingWorkerCount = inspectBoardPendingWorkers(ops, state, Array.isArray(sbList) ? sbList : null, nowMs, {
          ttlMs: 120_000,
          sidebarPartial: sbPartial,
        }).count;
      } else {
        pendingWorkerCount = activePendingLaunches(ops, state, nowMs, 95_000, { role: "worker" }).length;
      }
    }

    if (!elig.ok) {
      // Allow counting an in-flight worker launch on a fresh non-temp, non-stale managed board right before its first join/claim
      if (elig.reason === "unstarted_board" && pendingWorkerCount > 0) {
        const lastAct = lastBoardActivityMs(state);
        const notStale = !(maxBoardAgeHours > 0 && lastAct > 0 && nowMs - lastAct > maxBoardAgeHours * 3600_000);
        if (notStale) total += pendingWorkerCount;
      }
      continue;
    }

    const inProgCount = (state.tasks || []).filter((t) => t.status === "in_progress").length;
    total += inProgCount + pendingWorkerCount;
  }
  return total;
}

export function classifyBoardInProgressTasks(
  state,
  {
    sidebarEntries = [],
    sidebarFresh = false,
    ops = {},
    nowMs = Date.now(),
    staleMs = 15 * 60_000,
    stoppedGraceMs = 120_000,
  } = {},
) {
  const live = (state?.tasks || []).filter((t) => t.status !== "cancelled");
  const inProgTasks = live.filter((t) => t.status === "in_progress");
  if (!inProgTasks.length) {
    return { activeRunning: 0, stalledInProgress: 0, liveSource: sidebarFresh ? "sidebar" : "board" };
  }

  const agents = state?.agents && typeof state.agents === "object" ? state.agents : {};
  const lastActivityMs = (task) => {
    const a = task?.assignee ? agents[task.assignee] : null;
    const candidates = [task?.progressAt, task?.updatedAt, task?.claimedAt, a?.lastSeen]
      .map((v) => Date.parse(v || ""))
      .filter((n) => Number.isFinite(n) && n > 0);
    return candidates.length ? Math.max(...candidates) : 0;
  };

  if (!sidebarFresh) {
    let activeRunning = 0;
    for (const t of inProgTasks) {
      const ts = lastActivityMs(t);
      if (ts > 0 && nowMs - ts < staleMs) activeRunning++;
    }
    return {
      activeRunning,
      stalledInProgress: Math.max(0, inProgTasks.length - activeRunning),
      liveSource: "board",
    };
  }

  const usedSidebarIds = new Set();
  const convMap = ops?.conversationIdByAgent || {};
  let pendingPool = activePendingLaunches(ops, state, nowMs, 95_000, { role: "worker" }).length;
  const projectName = state?.project ? path.basename(String(state.project)) : "";
  const unresolved = [];
  let activeRunning = 0;
  let stalledInProgress = 0;

  // Pass 1: exact / conversationId-bound sidebar entries (highest precision)
  for (const t of inProgTasks) {
    const { entry } = matchSidebarForAssignee(sidebarEntries, t.assignee, convMap);
    if (entry) {
      if (entry.id) usedSidebarIds.add(entry.id);
      if (entry.is_in_progress) {
        activeRunning++;
      } else {
        const ts = lastActivityMs(t);
        if (ts > 0 && nowMs - ts < stoppedGraceMs) activeRunning++;
        else stalledInProgress++;
      }
    } else {
      unresolved.push(t);
    }
  }

  // Pass 2: match remaining tasks 1-to-1 against unmatched streaming chats belonging to this board
  const boardStreamingPool = (sidebarEntries || []).filter(
    (e) => e?.is_in_progress && (!e.id || !usedSidebarIds.has(e.id)) && sidebarTitleMatchesBoard(e.title, state?.swarm, projectName),
  );
  let poolIdx = 0;
  for (const t of unresolved) {
    if (poolIdx < boardStreamingPool.length) {
      poolIdx++;
      activeRunning++;
    } else if (pendingPool > 0) {
      pendingPool--;
      activeRunning++;
    } else {
      const ts = lastActivityMs(t);
      if (ts > 0 && nowMs - ts < staleMs) activeRunning++;
      else stalledInProgress++;
    }
  }

  return { activeRunning, stalledInProgress, liveSource: "sidebar" };
}

export function collectProjectLocks(loadedBoards, currentProject, currentSwarm, currentAssignee = "") {
  const normProj = currentProject ? path.resolve(String(currentProject)) : null;
  const sameBoard = [];
  const crossBoard = [];
  const byFile = new Map();

  for (const { state } of loadedBoards || []) {
    if (!state || state.finishedAt) continue;
    const p = state.project ? path.resolve(String(state.project)) : null;
    if (normProj && p !== normProj) continue;
    if (!normProj && p) continue;
    const sw = state.swarm || "default";
    for (const [filePath, info] of Object.entries(state.locks || {})) {
      if (!info?.by) continue;
      if (!byFile.has(filePath)) byFile.set(filePath, []);
      byFile.get(filePath).push({ swarm: sw, by: info.by, taskId: info.taskId ?? null });

      if (sw === currentSwarm) {
        if (info.by !== currentAssignee) sameBoard.push(`${filePath} (by ${info.by})`);
      } else {
        crossBoard.push(`${filePath} (by ${sw}/${info.by})`);
      }
    }
  }

  const conflicts = [];
  for (const [filePath, holders] of byFile.entries()) {
    const distinctSwarms = [...new Set(holders.map((h) => h.swarm))];
    if (distinctSwarms.length >= 2) {
      conflicts.push({
        file: filePath,
        holders: holders.map((h) => `${h.swarm}/${h.by}${h.taskId ? `#${h.taskId}` : ""}`),
      });
    }
  }
  return { sameBoard: sameBoard.slice(0, 10), crossBoard: crossBoard.slice(0, 12), conflicts };
}

export function blockedWaitingOnPeerBoards(state, blocked, projectBoards = []) {
  const self = String(state?.swarm || "default");
  const peers = (projectBoards || []).filter((b) => b && b.swarm && b.swarm !== self && !b.finished).map((b) => String(b.swarm));
  if (!peers.length || !blocked?.length) return [];
  const hits = new Set();
  for (const t of blocked) {
    const text = [t.result, ...(t.notes || []).slice(-3).map((n) => n?.text)].filter(Boolean).join("\n");
    const found = peers.filter((name) => text.includes(name));
    if (!found.length) return [];
    found.forEach((f) => hits.add(f));
  }
  return [...hits];
}

export function closeoutContextFingerprint(state, projectBoards = []) {
  const self = String(state?.swarm || "default");
  const tasks = (state?.tasks || []).map((t) => `${t.id}:${t.status}`).join(",");
  const peersDone = (projectBoards || [])
    .filter((b) => b && b.swarm !== self && b.finished)
    .map((b) => String(b.swarm))
    .sort()
    .join("|");
  return `${tasks}#${peersDone}`;
}

export function evaluateCloseoutReadiness(
  state,
  {
    sidebarEntries = [],
    ops = {},
    nowMs = Date.now(),
    managerIdleWaitSec = 60,
    managerWakeupCooldownSec = 900,
    maxManagerWakeupsPerBoard = 2,
    closeoutMaxBoardAgeHours = 6,
    ignoreTempProjects = true,
    projectBoards = [],
  } = {},
) {
  const elig = isEligibleAutoBoard(state, { nowMs, maxBoardAgeHours: closeoutMaxBoardAgeHours, ignoreTempProjects });
  if (!elig.ok) return { ready: false, reason: elig.reason };
  const knownWorkers = elig.knownWorkers;
  const live = (state.tasks || []).filter((t) => t.status !== "cancelled");

  const done = live.filter((t) => t.status === "done");
  const inProgress = live.filter((t) => t.status === "in_progress");
  const review = live.filter((t) => t.status === "review");
  const blocked = live.filter((t) => t.status === "blocked");
  const runnable = countWorkerRunnable(state);
  const todo = live.filter((t) => t.status === "todo");

  if (inProgress.length > 0) return { ready: false, reason: "tasks_in_progress" };
  if (activePendingLaunches(ops, state, nowMs).length > 0) return { ready: false, reason: "pending_launch_in_flight" };

  // Also check if a closeout manager recently checked in on the board (last 10 min)
  const recentMgrActive = Object.values(state.agents || {}).some((a) => {
    const n = String(a?.name || "").toLowerCase();
    const isCloseoutMgr = n.includes("-mgr-") || (String(a?.role || "").toLowerCase() === "manager" && ops.managerWakeups > 0);
    if (!isCloseoutMgr) return false;
    const seen = Date.parse(a?.lastSeen || 0);
    return Number.isFinite(seen) && seen > 0 && nowMs - seen < 600_000;
  });
  if (recentMgrActive) return { ready: false, reason: "manager_recently_active" };

  // Also check if any sidebar session belonging to this swarm is still actively streaming (by ID, exact name, or board-title match)
  if (sidebarHasStreamingForBoard(sidebarEntries, state, ops, knownWorkers)) {
    return { ready: false, reason: "sidebar_agent_streaming" };
  }

  // Is this board ready for Reviewer or Manager closeout?
  let triggerKind = null;
  let triggerReason = "";
  if (review.length > 0 && runnable === 0) {
    triggerKind = "manager_review_closeout";
    triggerReason = `有 ${review.length} 项任务待评审（done ${done.length}/${live.length}），需收官核查`;
  } else if (runnable === 0 && done.length === live.length) {
    triggerKind = "manager_final_finish";
    triggerReason = `全部 ${done.length}/${live.length} 项任务已 done，尚缺 Manager 终验与 swarmctl finish 结项`;
  } else if (runnable === 0 && blocked.length > 0) {
    triggerKind = "manager_blocked_triage";
    triggerReason = `已完成 ${done.length}/${live.length}，当前 ${blocked.length} 项 blocked 且无可执行波次（0 进行中 / 0 可领），需 Manager 介入处置`;
  } else if (runnable === 0 && todo.length > 0 && todo.every((t) => String(t.assignee || "").toLowerCase() === "manager")) {
    triggerKind = "manager_assigned_tail";
    triggerReason = `仅剩 ${todo.length} 项归属 Manager 的收尾任务，需唤醒收官 Manager`;
  }

  if (!triggerKind) return { ready: false, reason: "not_in_closeout_zone" };

  // Cross-board wait: every blocked task explicitly waits on another still-unfinished board of the same project.
  // Waking a Manager now only burns its wakeup budget (it can do nothing but re-mark blocked), so wait instead;
  // the wakeup budget is re-armed automatically once the peer board finishes (see closeoutContextFingerprint).
  if (triggerKind === "manager_blocked_triage") {
    const waitingOn = blockedWaitingOnPeerBoards(state, blocked, projectBoards);
    if (waitingOn.length) {
      return { ready: false, reason: "waiting_peer_board", waitingOn, triggerKind, triggerReason };
    }
  }

  const wakeups = Number(ops.managerWakeups || 0);
  if (wakeups >= maxManagerWakeupsPerBoard) {
    return { ready: false, reason: "manager_cap_reached", triggerKind, triggerReason, capReached: true };
  }
  const lastWake = Number(ops.lastManagerWakeAt || 0);
  if (lastWake > 0 && nowMs - lastWake < managerWakeupCooldownSec * 1000) {
    return { ready: false, reason: "manager_wakeup_cooldown", triggerKind, triggerReason };
  }

  const idleSince = Number(ops.idleSince || 0);
  if (managerIdleWaitSec > 0 && (!idleSince || nowMs - idleSince < managerIdleWaitSec * 1000)) {
    const remainingSec = idleSince ? Math.max(0, Math.ceil((managerIdleWaitSec * 1000 - (nowMs - idleSince)) / 1000)) : managerIdleWaitSec;
    return { ready: false, reason: "waiting_idle_grace", remainingSec, triggerKind, triggerReason, shouldMarkIdle: true };
  }

  return { ready: true, triggerKind, triggerReason };
}
