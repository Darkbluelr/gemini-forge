#!/usr/bin/env node
// Host-side Scenario A CLI (`swarm-launch`):
// Runs directly in the user's macOS Terminal (outside any app MCP sandbox), auto-detects
// the active project & most recently updated Swarm board, prevents rapid re-launch name
// collisions via a 60s local reservation cache, and launches 1-5 fresh Gemini Task Mode
// worker chats (with automatic recent-folder attachment) in one shot.

import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { existingBoardRoot, listProjects, openBoard, pushEvent } from "./store.js";
import { isReviewRequired, isolationPolicy } from "./board.js";
import {
  HARD_MAX_WORKERS,
  detectRunningGeminiInstances,
  formatLaunchOutcome,
  launchDesktopWorkers,
  normalizeWorkerName,
  probeDesktopLauncher,
  resolveTargetGeminiSpec,
} from "./launcher.js";
import { SupervisorCaseStore } from "./supervisor/case_store.js";
import { buildHandoverFocusBrief, isCheckpointHandoverTask } from "./supervisor/task_diagnostics.js";
import { releaseTaskForHandover } from "./supervisor/phases/recovery.js";

const IDLE_MS = (Number(process.env.SWARM_IDLE_SECONDS) || 90) * 1000;
export const RESERVATION_TTL_MS = 60_000;

export const USAGE = `Usage: swarm-launch [count] [project_dir] [options]

One-shot macOS launcher for local Gemini Task Mode Swarm workers (1 to ${HARD_MAX_WORKERS} per call).
Runs directly in your host terminal — never bypasses app sandboxes, never clicks approval dialogs, never loops.

Arguments:
  count                 Number of workers to launch: 1..${HARD_MAX_WORKERS} (default: 1)
  project_dir           Project folder path (default: auto-detected from cwd or latest active Swarm project)

Options:
  --swarm <name>        Swarm board name (default: most recently updated board in <project>/.swarm/)
  --names <a,b,...>     Explicit comma-separated worker names (max ${HARD_MAX_WORKERS})
  --role <role>         "worker" (default) or "reviewer"
  --reviewer            Shorthand for --role reviewer
  --cli                 Zero-MCP swarmctl + gbatch + Stop-on-Idle mode (default)
  --mcp                 Legacy Swarm Board MCP prompt mode
  --focus <text>        Optional short focus/task hint appended to worker prompt
  --task <id>           Pin launched worker to a specific task ID (auto-injects checkpoint handover context)
  --release-handover    When paired with --task <id>, safely checkpoint/release an in_progress poisoned task before launch
  --paste-only          Paste prompt into Task Mode without pressing Return
  --no-return           Stay on the last opened worker chat instead of returning to manager
  --target-pid <pid>    Target a specific running Gemini.app PID (when multiple Gemini apps run)
  --target-app <target> Target a specific Gemini .app path, bundle ID, or name (e.g. Gemini-2.app)
  --dry-run             Preview detected board, chosen names, and prompts without touching UI
  --probe               Read-only check of macOS Accessibility and Gemini UI readiness
  -h, --help            Show this help

Examples:
  swarm-launch                            # Auto-detect latest active board, launch 1 next free worker
  swarm-launch 3                          # Auto-detect latest active board, launch 3 next free workers
  swarm-launch 3 --swarm my-board         # Launch 3 workers on a specific named board
  swarm-launch 2 /path/to/project         # Launch 2 workers on a specific project's latest board
  swarm-launch --dry-run 3                # Preview without touching Gemini UI
  swarm-launch --probe                    # Check Accessibility & Gemini readiness`;

function reservationFilePath() {
  const home = process.env.SWARM_MCP_HOME || path.join(os.homedir(), ".swarm-mcp");
  return path.join(home, "recent-launches.json");
}

function reservationKey(project, swarm) {
  return `${path.resolve(project || ".")}::${swarm || "default"}`;
}

export function readRecentReservations(project, swarm, nowMs = Date.now(), ttlMs = RESERVATION_TTL_MS) {
  const file = reservationFilePath();
  try {
    const raw = JSON.parse(fs.readFileSync(file, "utf8"));
    const list = Array.isArray(raw?.[reservationKey(project, swarm)]) ? raw[reservationKey(project, swarm)] : [];
    return list
      .filter((entry) => entry?.name && typeof entry.at === "number" && nowMs - entry.at < ttlMs)
      .map((entry) => normalizeWorkerName(entry.name));
  } catch {
    return [];
  }
}

export function recordRecentReservations(project, swarm, names, nowMs = Date.now(), ttlMs = RESERVATION_TTL_MS) {
  if (!names?.length) return;
  const file = reservationFilePath();
  let data = {};
  try {
    data = JSON.parse(fs.readFileSync(file, "utf8")) || {};
  } catch {
    data = {};
  }
  // Prune expired entries across all keys so the cache stays tiny.
  for (const k of Object.keys(data)) {
    const kept = (Array.isArray(data[k]) ? data[k] : []).filter(
      (entry) => entry?.name && typeof entry.at === "number" && nowMs - entry.at < ttlMs,
    );
    if (kept.length) data[k] = kept;
    else delete data[k];
  }
  const key = reservationKey(project, swarm);
  let current = data[key] || [];
  for (const n of names) {
    const norm = normalizeWorkerName(n);
    if (!norm) continue;
    current = current.filter((e) => normalizeWorkerName(e.name) !== norm);
    current.push({ name: norm, at: nowMs });
  }
  data[key] = current;
  try {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, JSON.stringify(data, null, 2));
  } catch {}
}

export function parseLaunchCliArgs(argv) {
  const opts = {
    count: null,
    project: null,
    swarm: process.env.SWARM_NAME || null,
    swarmExplicit: Boolean(process.env.SWARM_NAME),
    names: null,
    role: "worker",
    mode: "cli",
    focus: null,
    taskId: null,
    releaseHandover: false,
    autoSend: true,
    returnToPreviousChat: true,
    targetPid: null,
    targetApp: null,
    dryRun: false,
    probe: false,
    help: false,
  };

  const positionals = [];
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "-h" || a === "--help") opts.help = true;
    else if (a === "--probe") opts.probe = true;
    else if (a === "--dry-run") opts.dryRun = true;
    else if (a === "--paste-only" || a === "--no-send") opts.autoSend = false;
    else if (a === "--no-return") opts.returnToPreviousChat = false;
    else if (a === "--reviewer") opts.role = "reviewer";
    else if (a === "--cli") opts.mode = "cli";
    else if (a === "--mcp") opts.mode = "mcp";
    else if (a === "--swarm" && argv[i + 1]) {
      opts.swarm = argv[++i];
      opts.swarmExplicit = true;
    } else if (a === "--role" && argv[i + 1]) opts.role = argv[++i];
    else if (a === "--focus" && argv[i + 1]) opts.focus = argv[++i];
    else if (a === "--task" && argv[i + 1]) {
      const tid = Number(argv[++i]);
      if (!Number.isInteger(tid) || tid <= 0) throw new Error("Invalid --task value");
      opts.taskId = tid;
    } else if (a === "--release-handover") opts.releaseHandover = true;
    else if (a === "--target-pid" && argv[i + 1]) {
      const p = Number(argv[++i]);
      if (!Number.isInteger(p) || p <= 0) throw new Error(`Invalid --target-pid value`);
      opts.targetPid = p;
    } else if (a === "--target-app" && argv[i + 1]) opts.targetApp = argv[++i];
    else if (a === "--names" && argv[i + 1]) {
      opts.names = argv[++i]
        .split(",")
        .map((x) => normalizeWorkerName(x))
        .filter(Boolean);
    } else if (a.startsWith("-")) {
      throw new Error(`Unknown option: ${a}\n\n${USAGE}`);
    } else {
      positionals.push(a);
    }
  }

  for (const pos of positionals) {
    if (opts.count === null && /^\d+$/.test(pos)) {
      opts.count = Number(pos);
    } else if (opts.project === null) {
      opts.project = pos;
    } else {
      throw new Error(`Unexpected extra argument: ${pos}`);
    }
  }

  if (opts.names?.length) {
    if (opts.names.length > HARD_MAX_WORKERS) {
      throw new Error(`At most ${HARD_MAX_WORKERS} worker names may be passed per call (got ${opts.names.length}).`);
    }
    opts.count = opts.names.length;
  } else {
    opts.count = opts.count ?? 1;
  }

  if (!opts.help && !opts.probe) {
    if (!Number.isInteger(opts.count) || opts.count < 1 || opts.count > HARD_MAX_WORKERS) {
      throw new Error(`Worker count must be between 1 and ${HARD_MAX_WORKERS} (got ${opts.count}).`);
    }
    if (!["worker", "reviewer"].includes(opts.role)) {
      throw new Error(`Role must be "worker" or "reviewer" (got "${opts.role}").`);
    }
  }

  return opts;
}

export function resolveTargetProject(explicitProject, cwd = process.cwd()) {
  if (explicitProject) {
    const abs = path.resolve(explicitProject);
    if (!fs.existsSync(abs)) {
      throw new Error(`Project path does not exist: ${abs}`);
    }
    return { project: abs, source: "argument" };
  }

  const fromCwd = existingBoardRoot(cwd);
  if (fromCwd) {
    return { project: fromCwd, source: "cwd" };
  }

  const known = listProjects()
    .filter((p) => p?.root && fs.existsSync(p.root))
    .sort((a, b) => Date.parse(b.usedAt || 0) - Date.parse(a.usedAt || 0));
  if (known.length) {
    return { project: known[0].root, source: "latest_swarm_project" };
  }

  throw new Error("Could not auto-detect an active Swarm project. Pass a project path: swarm-launch 2 /path/to/project");
}

export function resolveTargetSwarm(explicitSwarm, project) {
  if (explicitSwarm && String(explicitSwarm).trim()) {
    return { swarm: String(explicitSwarm).trim(), source: "argument" };
  }
  const swarmDir = path.join(project, ".swarm");
  try {
    const files = fs
      .readdirSync(swarmDir)
      .filter((f) => f.endsWith(".json") && !f.startsWith("."))
      .map((f) => {
        const full = path.join(swarmDir, f);
        const st = fs.statSync(full);
        return { name: f.slice(0, -5), mtimeMs: st.mtimeMs };
      })
      .sort((a, b) => b.mtimeMs - a.mtimeMs);
    if (files.length) {
      return { swarm: files[0].name, source: files.length > 1 ? "latest_active_board" : "project_board" };
    }
  } catch {}
  return { swarm: "default", source: "default" };
}

function isAgentLikelyActive(state, agent) {
  if (!agent || agent.status === "offline") return false;
  if (agent.waitingUntil && Date.parse(agent.waitingUntil) > Date.now()) return true;
  if ((state.tasks || []).some((t) => t.assignee === agent.name && t.status === "in_progress")) return true;
  return Date.now() - Date.parse(agent.lastSeen || 0) <= IDLE_MS;
}

export function swarmNamePrefix(swarm, role = "worker") {
  const cleanSwarm = String(swarm || "default")
    .trim()
    .toLowerCase()
    .replace(/[^\p{L}\p{N}-]+/gu, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 16)
    .replace(/-+$/g, "");
  if (!cleanSwarm || cleanSwarm === "default") {
    return role === "reviewer" ? "reviewer-" : "worker-";
  }
  return role === "reviewer" ? `${cleanSwarm}-rev` : `${cleanSwarm}-w`;
}

function escapeRegExp(s) {
  return String(s).replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

export function pickNextWorkerNames(state, count, role = "worker", reservedNames = [], swarm = null, ops = null) {
  const prefix = swarmNamePrefix(swarm ?? state?.swarm ?? "default", role);
  const prefixLow = normalizeWorkerName(prefix);
  const prefixRe = new RegExp(`(?:^|[^a-z0-9_-])${escapeRegExp(prefixLow)}(\\d+)(?=$|[^a-z0-9])`, "gi");
  const blocked = new Set(
    [
      ...Object.values(state?.agents || {})
        .filter((a) => isAgentLikelyActive(state, a))
        .map((a) => normalizeWorkerName(a.name)),
      ...(reservedNames || []).map((n) => normalizeWorkerName(n)),
    ].filter(Boolean),
  );

  // Strictly monotonic across all historical names on this board so offline names (w1/w2) are NEVER recycled
  // into collisions with still-open sidebar chats or stale ops.conversationIdByAgent entries.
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
  if (ops && typeof ops === "object") {
    for (const n of ops.spawnedNames || []) scan(n);
    for (const n of ops.managerNames || []) scan(n);
    for (const n of Object.keys(ops.conversationIdByAgent || {})) scan(n);
    for (const p of ops.pendingLaunches || []) {
      if (p?.name) scan(p.name);
    }
  }

  const chosen = [];
  let n = maxIdx + 1;
  while (chosen.length < count && n < maxIdx + count + 200) {
    const candidate = `${prefix}${n}`;
    if (!blocked.has(normalizeWorkerName(candidate)) && !chosen.includes(candidate)) {
      chosen.push(candidate);
    }
    n++;
  }
  return chosen;
}

export async function runLaunchCli(argv = process.argv.slice(2), deps = {}) {
  const log = deps.log || ((s) => process.stdout.write(`${s}\n`));
  const errLog = deps.errLog || ((s) => process.stderr.write(`${s}\n`));
  const cwd = deps.cwd || process.cwd();
  const nowMs = deps.nowMs ?? Date.now();

  let opts;
  try {
    opts = parseLaunchCliArgs(argv);
  } catch (err) {
    errLog(`Error: ${err.message}`);
    return 2;
  }

  if (opts.help) {
    log(USAGE);
    return 0;
  }

  if (opts.probe) {
    const probe = await probeDesktopLauncher(deps.launcherOptions || {});
    log(JSON.stringify(probe, null, 2));
    return probe.ok ? 0 : 1;
  }

  let resolvedProj;
  try {
    resolvedProj = resolveTargetProject(opts.project, cwd);
  } catch (err) {
    errLog(`Error: ${err.message}`);
    return 1;
  }

  const resolvedSwarm = resolveTargetSwarm(opts.swarmExplicit ? opts.swarm : null, resolvedProj.project);
  const store = await openBoard(resolvedSwarm.swarm, resolvedProj.project);
  const recentReserved = readRecentReservations(resolvedProj.project, resolvedSwarm.swarm, nowMs);
  let boardOps = null;
  try {
    boardOps = new SupervisorCaseStore().readBoardOps(resolvedProj.project, resolvedSwarm.swarm);
  } catch {}

  const boardInfo = await store.view((state) => {
    const activeAgents = Object.values(state.agents || {})
      .filter((a) => isAgentLikelyActive(state, a))
      .map((a) => normalizeWorkerName(a.name));
    const openTodos = (state.tasks || []).filter((t) => t.status === "todo");
    const doneIds = new Set((state.tasks || []).filter((t) => t.status === "done").map((t) => t.id));
    const runnableTodos = openTodos
      .filter((t) => !t.assignee && (t.dependsOn || []).every((d) => doneIds.has(d)))
      .sort((a, b) => (isCheckpointHandoverTask(b) ? 1 : 0) - (isCheckpointHandoverTask(a) ? 1 : 0) || a.id - b.id);
    const targetTask = opts.taskId != null ? (state.tasks || []).find((t) => t.id === opts.taskId) || null : null;
    const allReserved = [...recentReserved, ...(boardOps?.spawnedNames || [])];
    return {
      swarm: state.swarm || resolvedSwarm.swarm,
      project: state.project || resolvedProj.project,
      goal: state.goal || null,
      requireReview: isReviewRequired(state),
      isolationMode: isolationPolicy(state).mode,
      activeAgents,
      openTodos,
      runnableTodos,
      targetTask,
      suggestedNames: pickNextWorkerNames(
        state,
        opts.count,
        opts.role,
        allReserved,
        state.swarm || resolvedSwarm.swarm,
        boardOps,
      ),
    };
  });

  const names = opts.names?.length ? opts.names : boardInfo.suggestedNames;
  const conflict = names.filter((n) => boardInfo.activeAgents.includes(n));
  if (conflict.length) {
    errLog(
      `Error: agent(s) already active on swarm "${boardInfo.swarm}": ${conflict.join(", ")}. Omit --names to auto-pick free names.`,
    );
    return 1;
  }

  let focus = opts.focus;
  if (opts.taskId != null && boardInfo.targetTask && !focus) {
    focus = isCheckpointHandoverTask(boardInfo.targetTask) || opts.releaseHandover
      ? buildHandoverFocusBrief({ task: boardInfo.targetTask })
      : `请直接认领并推进指定任务 #${boardInfo.targetTask.id}（${boardInfo.targetTask.title}）。`;
  } else if (!focus && opts.role === "worker" && boardInfo.openTodos.length) {
    const handoverTodo = boardInfo.openTodos.find((t) => isCheckpointHandoverTask(t));
    if (handoverTodo && names.length === 1) {
      focus = buildHandoverFocusBrief({ task: handoverTodo });
    } else {
      const preview = boardInfo.openTodos
        .slice(0, 3)
        .map((t) => `#${t.id} ${t.title}`)
        .join("; ");
      focus = opts.mode === "cli"
        ? `当前看板有 ${boardInfo.openTodos.length} 个待执行任务（如 ${preview}），请直接认领推进。`
        : `Board has ${boardInfo.openTodos.length} open todo task(s) (e.g. ${preview}). Call task_claim() immediately.`;
    }
  }

  // Pre-assign a concrete unassigned runnable task to each worker whenever possible so every launched
  // Gemini conversation gets an explicit `【T<NN>】` badge on Line 1 (making sidebar titles identify the task).
  const assignedTaskByIdx = names.map((_, idx) => {
    if (opts.taskId != null && idx === 0) return boardInfo.targetTask;
    if (opts.role === "worker" && opts.taskId == null) return boardInfo.runnableTodos[idx] || null;
    return null;
  });

  const reservedByWorker = new Map();
  if (!opts.dryRun) {
    if (opts.taskId != null && names.length === 1 && opts.releaseHandover && boardInfo.targetTask?.status === "in_progress") {
      const rel = await releaseTaskForHandover(
        store,
        opts.taskId,
        "策略拦截/检查点交接自动释放旧锁并换干净新窗接力",
        { reserveFor: names[0], handoffSummary: focus || "" },
      );
      if (rel.released) reservedByWorker.set(names[0], opts.taskId);
    } else {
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
              pushEvent(st, "launch-cli", "task_reserved", `launch-cli reserved #${t.id} for ${name}`);
              reservedByWorker.set(name, t.id);
            }
          }
        });
      }
    }
  }

  const workers = names.map((name, idx) => {
    const assigned = assignedTaskByIdx[idx];
    const effectiveTaskId = opts.taskId != null && idx === 0
      ? opts.taskId
      : (assigned && (opts.dryRun || reservedByWorker.get(name) === assigned.id) ? assigned.id : null);
    let workerFocus = focus;
    if (!opts.focus && assigned && effectiveTaskId != null) {
      workerFocus = isCheckpointHandoverTask(assigned) || (opts.taskId != null && idx === 0 && opts.releaseHandover)
        ? buildHandoverFocusBrief({ task: assigned })
        : `请直接认领并推进指定任务 #${assigned.id}（${assigned.title}）。`;
    }
    return {
      name,
      role: opts.role,
      focus: workerFocus,
      mode: opts.mode,
      ...(effectiveTaskId != null ? { taskId: effectiveTaskId } : {}),
      ...(assigned?.title && effectiveTaskId != null ? { taskTitle: assigned.title } : {}),
    };
  });
  let targetSpec = { targetPid: opts.targetPid, targetBundleId: null, targetAppPath: null };
  if (!opts.targetPid && opts.targetApp) {
    const t = String(opts.targetApp).trim();
    if (t.endsWith(".app") || t.includes("/")) targetSpec.targetAppPath = t;
    else if (t.includes(".")) targetSpec.targetBundleId = t;
    else targetSpec = { ...targetSpec, appName: t };
    const live = await detectRunningGeminiInstances();
    targetSpec = resolveTargetGeminiSpec(targetSpec, live);
  } else if (!opts.targetPid && !opts.targetApp) {
    try {
      const ops = new SupervisorCaseStore().readBoardOps(boardInfo.project, boardInfo.swarm);
      if (ops?.targetGemini) {
        const live = await detectRunningGeminiInstances();
        targetSpec = resolveTargetGeminiSpec(ops.targetGemini, live);
      }
    } catch {}
  }

  log(`Swarm board : ${boardInfo.swarm} (${resolvedSwarm.source}) in ${boardInfo.project} (${resolvedProj.source})`);
  if (boardInfo.goal) log(`Goal        : ${boardInfo.goal}`);
  if (targetSpec.targetPid || targetSpec.targetAppPath || targetSpec.targetBundleId) {
    log(`Target app  : pid=${targetSpec.targetPid || "auto"} app=${targetSpec.targetAppPath || targetSpec.targetBundleId || "default"}`);
  }
  if (recentReserved.length) log(`Recently launched (<60s, skipped): ${recentReserved.join(", ")}`);
  log(`Launching   : ${workers.map((w) => `${w.name} (${w.role})`).join(", ")} [mode=${opts.mode}, autoSend=${opts.autoSend}, dryRun=${opts.dryRun}]`);

  const res = await launchDesktopWorkers({
    workers,
    project: boardInfo.project,
    swarm: boardInfo.swarm,
    mode: opts.mode,
    autoSend: opts.autoSend,
    requireTaskMode: true,
    requireReview: boardInfo.requireReview,
    isolationMode: boardInfo.isolationMode,
    returnToPreviousChat: opts.returnToPreviousChat,
    targetPid: targetSpec.targetPid,
    targetBundleId: targetSpec.targetBundleId,
    targetAppPath: targetSpec.targetAppPath,
    dryRun: opts.dryRun,
    ...(deps.launcherOptions || {}),
  });

  if (!opts.dryRun) {
    const launchedEntries = (res.results || []).filter((r) => r.pasted || r.submitted || r.status === "launched");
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
    const launchedNames = launchedEntries.map((r) => r.name);
    if (launchedNames.length) {
      recordRecentReservations(boardInfo.project, boardInfo.swarm, launchedNames, nowMs);
      try {
        const caseStore = new SupervisorCaseStore();
        const ops = caseStore.readBoardOps(boardInfo.project, boardInfo.swarm);
        const boundAt = Date.now();
        ops.spawnedNames = [...(ops.spawnedNames || []), ...launchedNames];
        ops.conversationIdByAgent = ops.conversationIdByAgent || {};
        ops.conversationBoundAtByAgent = ops.conversationBoundAtByAgent || {};
        ops.pendingLaunches = ops.pendingLaunches || [];
        for (const r of launchedEntries) {
          if (r.conversationId) {
            ops.conversationIdByAgent[r.name] = r.conversationId;
            ops.conversationBoundAtByAgent[r.name] = boundAt;
          }
          const resTaskId = reservedByWorker.get(r.name);
          ops.pendingLaunches.push({
            name: r.name,
            at: boundAt,
            conversationId: r.conversationId || null,
            role: opts.role,
            ...(resTaskId != null ? { taskId: resTaskId } : {}),
          });
        }
        caseStore.writeBoardOps(boardInfo.project, boardInfo.swarm, ops);
      } catch {}
    }
  }

  log("");
  log(formatLaunchOutcome(res));
  return res.ok ? 0 : 1;
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === path.resolve(fileURLToPath(import.meta.url));
if (isMain) {
  runLaunchCli().then((code) => process.exit(code));
}
