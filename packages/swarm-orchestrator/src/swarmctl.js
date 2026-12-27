#!/usr/bin/env node
// Zero-MCP, Stop-on-Idle CLI for local Swarm Board coordination.
// Runs via Gemini Desktop App's built-in run_command (0 MCP Schema tax, 0 zombie processes,
// 0 busy-wait polling). Shares the exact .swarm/<board>.json file and lock format with Dashboard.

import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {
  baseCommit,
  changedFiles,
  isReviewRequired,
  isolationPolicy,
  projectPath,
  returnStalledTasks,
  reviewPolicy,
  startRound,
  validateReviewSubmission,
} from "./board.js";
import { snapshot } from "./server.js";
import {
  detectProject,
  openBoard,
  pushEvent,
  unreadMessages,
} from "./store.js";
import {
  checkpointHandoverWorktree,
  checkWorktreeSwitchSafety,
  cleanupTaskWorktree,
  isEphemeralDirtyPath,
  isGitRepoWithHead,
  listMainDirtyFiles,
  mergeAndCleanupTaskWorktree,
  normalizeRepoRelPath,
  pathsOverlap,
  prepareTaskWorktree,
  resolveMainRepoRoot,
  verifyUpstreamLanded,
} from "./worktree.js";

const PRIORITY_ORDER = { high: 0, normal: 1, low: 2 };
const now = () => new Date().toISOString();

function depsDone(state, task) {
  return (task.dependsOn || []).every(
    (id) => state.tasks.find((t) => t.id === id)?.status === "done",
  );
}

function isHandoverTask(t) {
  if (!t) return false;
  if (t.handover && (t.handover.summary || t.handover.from)) return true;
  if (String(t.worktree?.status || "").toLowerCase() === "handover") return true;
  return false;
}

function sortClaimable(list, agent) {
  return list.sort((a, b) => {
    const mine = agent ? Number(b.assignee === agent) - Number(a.assignee === agent) : 0;
    const handover = Number(isHandoverTask(b)) - Number(isHandoverTask(a));
    return (
      mine ||
      handover ||
      (PRIORITY_ORDER[a.priority || "normal"] ?? 1) - (PRIORITY_ORDER[b.priority || "normal"] ?? 1) ||
      a.id - b.id
    );
  });
}

function makeUpstreamVerifyCache(state) {
  let loaded = false;
  let gitInfo = null;
  let dirtyMain = null;
  return {
    check(task, isolationOverride = null) {
      const boardIso = isolationPolicy(state).mode;
      const effIso = isolationOverride || task.isolation || boardIso;
      if (effIso !== "worktree" || !(task.dependsOn?.length > 0) || !state?.project) {
        return { ok: true, skipped: true, blockers: [] };
      }
      if (!loaded) {
        loaded = true;
        gitInfo = isGitRepoWithHead(state.project);
        dirtyMain = gitInfo.ok ? listMainDirtyFiles(state.project) : [];
      }
      if (!gitInfo.ok) return { ok: true, skipped: true, blockers: [] };
      return verifyUpstreamLanded(state.project, state, task, { gitInfo, dirtyMain });
    },
  };
}

export function partitionRunnableTasks(state, agent = null, { isolationOverride = null } = {}) {
  const candidates = sortClaimable(
    (state.tasks || []).filter(
      (t) =>
        t.status === "todo" &&
        (!t.assignee || (agent && t.assignee === agent)) &&
        depsDone(state, t),
    ),
    agent,
  );
  const cache = makeUpstreamVerifyCache(state);
  const runnable = [];
  const upstreamBlocked = [];
  for (const t of candidates) {
    const up = cache.check(t, isolationOverride);
    if (up.ok) runnable.push(t);
    else upstreamBlocked.push({ task: t, upstream: up });
  }
  return { runnable, upstreamBlocked };
}

export function runnableTasks(state, agent = null, opts = {}) {
  return partitionRunnableTasks(state, agent, opts).runnable;
}

export function countWaveRunnable(state) {
  const cache = makeUpstreamVerifyCache(state);
  return (state.tasks || []).filter((t) => t.status === "todo" && depsDone(state, t) && cache.check(t).ok).length;
}

function generateClaimToken() {
  return crypto.randomBytes(4).toString("hex");
}

function extractClaimToken(flags) {
  const raw = flags?.["claim-token"] ?? flags?.token ?? "";
  if (raw === true || raw === false || raw == null) return "";
  return String(raw).trim();
}

function formatOwnershipFailure(code, { id, title = "", owner = null, status = "", agent = "", claimEpoch = 0 } = {}, action = "modify") {
  if (code === "CLAIM_TOKEN_REQUIRED") {
    return `[SWARM_CLAIM_TOKEN_REQUIRED] Refused to ${action} #${id} ("${title}"): active claim lease (epoch=${claimEpoch || 1}) requires \`--claim-token <token>\` printed in your \`swarmctl claim\` output. If THIS window claimed #${id}, re-run with your ClaimToken; if you are an older/stale window, STOP IMMEDIATELY.`;
  }
  if (code === "STALE_CLAIM") {
    return `[SWARM_STALE_CLAIM] Refused to ${action} #${id} ("${title}"): claim lease token does not match current active claim (owner=${owner || "(unclaimed)"}, status=${status}, epoch=${claimEpoch || 0}). Another window/claim has superseded yours — STOP editing/merging immediately.`;
  }
  return `[SWARM_NOT_ASSIGNEE] Refused to ${action} #${id} ("${title}"): currently owned by ${owner || "(unclaimed)"} (status=${status}), not ${agent}. Stop editing/merging this task immediately (pass --force only if intentionally overriding).`;
}

function assertTaskOwnership(state, task, agent, { force = false, claimToken = "" } = {}) {
  if (force) return { ok: true };
  const role = String(state.agents?.[agent]?.role || "worker").trim().toLowerCase();
  if (role === "manager") return { ok: true };
  if (role === "reviewer" && (task.status === "review" || !task.assignee || task.assignee === agent)) {
    if (task.assignee === agent && task.status === "in_progress" && task.claimToken && claimToken && claimToken !== task.claimToken) {
      return { ok: false, code: "STALE_CLAIM", owner: task.assignee, status: task.status, claimEpoch: task.claimEpoch || 1 };
    }
    return { ok: true };
  }
  if (task.assignee && task.assignee !== agent) {
    return { ok: false, code: "NOT_ASSIGNEE", owner: task.assignee, status: task.status, claimEpoch: task.claimEpoch || 0 };
  }
  if (!task.assignee && task.status === "todo") {
    return { ok: false, code: "NOT_ASSIGNEE", owner: null, status: task.status, claimEpoch: task.claimEpoch || 0 };
  }
  if (task.status === "in_progress" && task.claimToken) {
    if (!claimToken) {
      return { ok: false, code: "CLAIM_TOKEN_REQUIRED", owner: task.assignee || null, status: task.status, claimEpoch: task.claimEpoch || 1 };
    }
    if (claimToken !== task.claimToken) {
      return { ok: false, code: "STALE_CLAIM", owner: task.assignee || null, status: task.status, claimEpoch: task.claimEpoch || 1 };
    }
  } else if (claimToken && task.claimToken !== claimToken) {
    return { ok: false, code: "STALE_CLAIM", owner: task.assignee || null, status: task.status, claimEpoch: task.claimEpoch || 0 };
  }
  return { ok: true };
}

function ensureAgent(state, name, role = "worker") {
  if (!name) throw new Error("--agent <name> is required");
  let a = state.agents[name];
  if (!a) {
    a = {
      name,
      role,
      client: "swarmctl",
      about: null,
      status: "online",
      joinedAt: now(),
      lastSeen: now(),
      msgCursor: 0,
      eventCursor: state.seq.event || 0,
    };
    state.agents[name] = a;
    pushEvent(state, name, "join", `${name} joined as ${role} (swarmctl)`);
  } else {
    a.status = "online";
    a.lastSeen = now();
    if (role && !a.role) a.role = role;
  }
  return a;
}

function takeUnread(state, name) {
  const a = state.agents[name];
  if (!a) return [];
  const msgs = unreadMessages(state, name);
  if (msgs.length) a.msgCursor = msgs.at(-1).id;
  return msgs;
}

function stripWorktreeRelPrefix(rel) {
  return String(rel || "")
    .replace(/\\/g, "/")
    .replace(/^\.\//, "")
    .replace(/^\.swarm\/worktrees\/[^/]+\//, "");
}

function normalizePathKey(p, project) {
  const clean = String(p || "").trim();
  if (!clean) return "";
  if (project && path.isAbsolute(clean)) {
    const projAbs = path.resolve(project);
    const cleanAbs = path.resolve(clean);
    let rel = path.relative(projAbs, cleanAbs);
    if (rel.startsWith("..") || path.isAbsolute(rel)) {
      try {
        const projReal = fs.realpathSync(projAbs);
        const cleanReal = fs.existsSync(cleanAbs) ? fs.realpathSync(cleanAbs) : cleanAbs;
        const rel2 = path.relative(projReal, cleanReal);
        if (rel2 && !rel2.startsWith("..") && !path.isAbsolute(rel2)) rel = rel2;
      } catch {
        // fall through
      }
    }
    if (rel && !rel.startsWith("..") && !path.isAbsolute(rel)) {
      return stripWorktreeRelPrefix(rel);
    }
  }
  const normClean = clean.replace(/\\/g, "/");
  const wtMatch = normClean.match(/(?:^|\/)\.swarm\/worktrees\/[^/]+\/(.+)$/);
  if (wtMatch) return wtMatch[1].replace(/^\.\//, "");
  return stripWorktreeRelPrefix(clean);
}

const CROSS_BOARD_LOCK_MAX_AGE_MS = 90 * 60_000;

export function findCrossBoardActiveLocks(
  projectRoot,
  currentSwarm,
  keys,
  { nowMs = Date.now(), maxLockAgeMs = CROSS_BOARD_LOCK_MAX_AGE_MS } = {},
) {
  if (!projectRoot || !Array.isArray(keys) || !keys.length) return [];
  const wanted = new Set(keys);
  const boardDir = path.join(path.resolve(projectRoot), ".swarm");
  let files = [];
  try {
    files = fs.readdirSync(boardDir);
  } catch {
    return [];
  }
  const curName = String(currentSwarm || "default").trim().toLowerCase();
  const hits = [];
  for (const f of files) {
    if (!f.endsWith(".json") || f.startsWith(".")) continue;
    const base = f.slice(0, -5);
    if (base.toLowerCase() === curName) continue;
    let data = null;
    try {
      data = JSON.parse(fs.readFileSync(path.join(boardDir, f), "utf8"));
    } catch {
      continue;
    }
    if (!data || data.finishedAt || !data.locks || typeof data.locks !== "object") continue;
    const otherSwarm = String(data.swarm || base);
    if (otherSwarm.toLowerCase() === curName) continue;
    const tasks = Array.isArray(data.tasks) ? data.tasks : [];
    const agents = data.agents && typeof data.agents === "object" ? data.agents : {};

    for (const [rawLockPath, info] of Object.entries(data.locks)) {
      if (!info?.by) continue;
      const normKey = normalizePathKey(rawLockPath, projectRoot);
      if (!wanted.has(normKey)) continue;

      const task = info.taskId != null ? tasks.find((t) => t.id === info.taskId) : null;
      // Ignore leftover lock if its owning task already left in_progress
      if (task && task.status !== "in_progress") continue;

      const holderAgent = agents[info.by] || null;
      const timestamps = [info.at, holderAgent?.lastSeen, task?.progressAt, task?.updatedAt]
        .map((v) => Date.parse(v || ""))
        .filter((n) => Number.isFinite(n) && n > 0);
      const latestMs = timestamps.length ? Math.max(...timestamps) : 0;
      // Ignore stale zombie locks (> 90m completely silent) so dead historical boards never deadlock live work
      if (latestMs > 0 && nowMs - latestMs > maxLockAgeMs) continue;

      hits.push({
        file: normKey,
        swarm: otherSwarm,
        by: info.by,
        taskId: info.taskId ?? null,
        ageMin: latestMs > 0 ? Math.max(0, Math.round((nowMs - latestMs) / 60_000)) : 0,
      });
    }
  }
  return hits;
}

function parseArgs(argv) {
  const flags = {};
  const positionals = [];
  const VALUE_FLAGS = new Set([
    "project", "swarm", "agent", "role", "goal", "file", "title", "desc", "description",
    "assignee", "priority", "depends", "task", "id", "pct", "progress", "eta", "note",
    "summary", "result", "status", "key", "value", "to", "text", "reply-to",
    "review", "review-ref", "reviewer", "broadcast", "isolation", "claim-token", "token",
  ]);
  const OPTIONAL_VALUE_RE = /^(?:on|off|true|false|yes|no|1|0|auto|clear)$/i;
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--") {
      positionals.push(...argv.slice(i + 1));
      break;
    }
    if (a.startsWith("--")) {
      const eq = a.indexOf("=");
      if (eq > 0) {
        flags[a.slice(2, eq)] = a.slice(eq + 1);
      } else {
        const key = a.slice(2);
        if (VALUE_FLAGS.has(key) && i + 1 < argv.length) {
          flags[key] = argv[++i];
        } else if (key === "require-review" && i + 1 < argv.length && OPTIONAL_VALUE_RE.test(argv[i + 1])) {
          flags[key] = argv[++i];
        } else {
          flags[key] = true;
        }
      }
    } else if (a === "-h") {
      flags.help = true;
    } else {
      positionals.push(a);
    }
  }
  return { cmd: positionals[0] || "help", rest: positionals.slice(1), flags };
}

function parseRequireReviewFlag(flags) {
  if (flags["no-require-review"]) return false;
  if (flags["require-review"] === undefined) return undefined;
  const raw = flags["require-review"];
  if (raw === true) return true;
  const s = String(raw).trim().toLowerCase();
  if (["auto", "clear", "default"].includes(s)) return null;
  if (["off", "false", "no", "0"].includes(s)) return false;
  if (["on", "true", "yes", "1"].includes(s)) return true;
  throw new Error(`Invalid --require-review value "${raw}". Use on, off, or auto.`);
}

function parseIsolationFlag(flags, { allowAuto = true, allowShorthand = false } = {}) {
  if (allowShorthand && (flags["no-worktree"] || flags.shared === true)) return "shared";
  if (flags.isolation === undefined) return undefined;
  const raw = flags.isolation;
  if (raw === true) {
    throw new Error(`Missing value for --isolation. Use ${allowAuto ? "worktree, shared, or auto" : "worktree or shared"}.`);
  }
  const s = String(raw).trim().toLowerCase();
  if (allowAuto && ["auto", "clear", "default"].includes(s)) return null;
  if (s === "worktree" || s === "shared") return s;
  throw new Error(
    `Invalid --isolation value "${raw}". Use ${allowAuto ? "worktree, shared, or auto" : "worktree or shared"}.`,
  );
}

function formatUnreadBlock(messages) {
  if (!Array.isArray(messages) || !messages.length) return "";
  const shown = messages.slice(-10);
  const omitted = messages.length - shown.length;
  const header = omitted > 0 ? `\nUnread messages (showing latest ${shown.length} of ${messages.length}):\n` : "\nUnread messages:\n";
  return header + shown.map((m) => `  #${m.id} [${m.from}]: ${m.content}`).join("\n");
}

function readStdin() {
  if (process.stdin.isTTY) return "";
  return fs.readFileSync(0, "utf8");
}

function fmtTaskBlock(t, notes = {}, locks = {}) {
  const out = [
    `TASK #${t.id} [${t.status}] (${t.priority || "normal"}): ${t.title}`,
  ];
  if (t.assignee) out.push(`Assignee: ${t.assignee}`);
  if (t.dependsOn?.length) out.push(`DependsOn: ${t.dependsOn.map((d) => `#${d}`).join(", ")}`);
  if (t.description) out.push(`Brief:\n${t.description}`);
  if (t.handover && (t.handover.summary || t.handover.from)) {
    out.push(
      `CHECKPOINT HANDOVER (from ${t.handover.from || "previous-worker"}${t.handover.commitSha ? `, commit ${String(t.handover.commitSha).slice(0, 8)}` : ""}):\n  ${t.handover.summary || "Resume from checkpoint and complete remaining verification/review."}`,
    );
  }
  if (t.notes?.length) {
    out.push("Task Notes:");
    for (const n of t.notes.slice(-5)) out.push(`  - [${n.by}] ${n.text}`);
  }
  const noteKeys = Object.keys(notes || {});
  if (noteKeys.length) {
    out.push("Shared Board Notes:");
    for (const k of noteKeys) {
      const v = String(notes[k].value || "");
      // Keep short notes inline; summarize long multi-line rule notes as pointers so `swarmctl claim`
      // stdout does not echo multi-KB imperative instructions that trigger client POLICY_DECISION_DENY.
      if (v.length <= 240 && !v.includes("\n")) {
        out.push(`  - ${k}: ${v}`);
      } else {
        out.push(`  - ${k}: (${Buffer.byteLength(v, "utf8")}B — run \`swarmctl note-get --key ${k}\` if needed)`);
      }
    }
  }
  const lockEntries = Object.entries(locks || {});
  if (lockEntries.length) {
    out.push(`Active Locks (${lockEntries.length}): ` + lockEntries.map(([p, l]) => `${p}@${l.by}`).join(", "));
  }
  return out.join("\n");
}

const USAGE = `swarmctl — Zero-MCP, Stop-on-Idle CLI for local Swarm Board

Global flags: --project <dir>  --swarm <本次任务中文名>  --agent <name>  --json
Naming rule : Always name new swarms with a concise task name (e.g. --swarm "用户认证重构"); avoid "default".

Commands:
  join      --agent <name> [--role worker|manager|reviewer] [--goal "..."] [--new-round] [--require-review [on|off|auto]] [--isolation worktree|shared|auto]
  config    [--require-review on|off|auto] [--isolation worktree|shared|auto]   (Inspect or update board policy toggles)
  status    Show board totals, runnable count, agents, tasks, locks, and notes
  create    --agent <name> (--file <json> | stdin JSON | --title "..." [--desc "..."] [--depends 1,2] [--isolation worktree|shared])
  claim     --agent <name> [--task <id>] [--takeover] [--allow-multi] [--isolation worktree|shared | --shared | --no-worktree] [--reclaim-stale]   (1-task-per-window; prints [SWARM_IDLE] if nothing runnable -> STOP TURN)
  lock      --agent <name> <file1> [file2 ...] [--task <id>]
  unlock    --agent <name> [file1 ...]
  progress  --agent <name> --task <id> --pct <0-100> [--eta "..."] [--note "..."]
  done      --agent <name> --task <id> --summary "..." [--status done|review|blocked|todo] [--review PASS|PASS_WITH_MINOR_FIXES --review-ref <harness_review_id>] [--broadcast "..."] [--force]
  note-set  --agent <name> --key <k> (--value <v> | --file <p> | stdin)
  note-get  [--key <k>]
  msg       --agent <name> --to <agent|*> --text "..." [--needs-reply] [--reply-to <id>]
  inbox     --agent <name>
  finish    --agent <name> [--summary "..."] [--force]  (Manager only; refuses open tasks unless --force)`;

export async function runSwarmCtl(argv = process.argv.slice(2), io = { stdout: process.stdout, stderr: process.stderr, stdinText: null }) {
  const { cmd, rest, flags } = parseArgs(argv);
  if (flags.help || cmd === "help" || cmd === "--help") {
    io.stdout.write(USAGE + "\n");
    return 0;
  }

  const swarm = String(flags.swarm || process.env.SWARM_NAME || "default").trim() || "default";
  const rawProject = flags.project || process.env.SWARM_PROJECT || detectProject(process.cwd()) || process.cwd();
  const project = projectPath(resolveMainRepoRoot(rawProject));
  const agent = String(flags.agent || process.env.SWARM_AGENT || "").trim();
  const asJson = Boolean(flags.json);
  const emit = (obj, text) => {
    io.stdout.write((asJson ? JSON.stringify(obj, null, 2) : text) + "\n");
  };

  const store = await openBoard(swarm, project);

  if (cmd === "config") {
    const reqRev = parseRequireReviewFlag(flags);
    const iso = parseIsolationFlag(flags, { allowAuto: true });
    const force = Boolean(flags.force);
    if (iso !== undefined && !force) {
      const preState = await store.view();
      const prevIso = isolationPolicy(preState);
      const targetMode = iso === null ? "worktree" : iso;
      const isSwitchingToWorktree = targetMode === "worktree" && (prevIso.mode === "shared" || iso === "worktree");
      if (isSwitchingToWorktree) {
        const safety = checkWorktreeSwitchSafety(preState.project || project, preState, { force: false });
        if (!safety.ok) {
          emit(
            {
              ok: false,
              code: safety.code,
              dirtyFiles: safety.dirtyFiles,
              activeSharedTaskIds: safety.activeSharedTaskIds,
              detail: safety.detail,
            },
            `[SWARM_WORKTREE_SWITCH_BLOCKED] (${safety.code}) ${safety.detail}`,
          );
          return 1;
        }
      }
    }
    const res = await store.update((state) => {
      if (project && !state.project) state.project = project;
      if (reqRev !== undefined) {
        if (reqRev === null) delete state.requireReview;
        else state.requireReview = reqRev;
        const actor = agent || "config";
        pushEvent(state, actor, "config", `${actor} set requireReview=${reqRev === null ? "auto" : String(reqRev)}`);
      }
      if (iso !== undefined) {
        if (iso === null) delete state.isolationMode;
        else state.isolationMode = iso;
        const actor = agent || "config";
        pushEvent(state, actor, "config", `${actor} set isolationMode=${iso === null ? "auto" : iso}`);
      }
      const policy = reviewPolicy(state);
      const isoPolicy = isolationPolicy(state);
      return {
        swarm: state.swarm,
        project: state.project || null,
        requireReview: policy.required,
        requireReviewSource: policy.source,
        requireReviewExplicit: policy.explicit,
        isolationMode: isoPolicy.mode,
        isolationSource: isoPolicy.source,
        isolationExplicit: isoPolicy.explicit,
      };
    });
    emit(
      res,
      `[SWARM_CONFIG] swarm=${res.swarm} requireReview=${res.requireReview ? "ON" : "OFF"} (source=${res.requireReviewSource}) isolation=${res.isolationMode} (source=${res.isolationSource})`,
    );
    return 0;
  }

  if (cmd === "join") {
    const role = String(flags.role || "worker").trim().toLowerCase();
    const goal = flags.goal ? String(flags.goal) : null;
    const reqRev = parseRequireReviewFlag(flags);
    const iso = parseIsolationFlag(flags, { allowAuto: true });
    const force = Boolean(flags.force);
    if (iso === "worktree" && !force) {
      const preState = await store.view();
      const safety = checkWorktreeSwitchSafety(preState.project || project, preState, { force: false });
      if (!safety.ok) {
        emit(
          {
            ok: false,
            code: safety.code,
            dirtyFiles: safety.dirtyFiles,
            activeSharedTaskIds: safety.activeSharedTaskIds,
            detail: safety.detail,
          },
          `[SWARM_WORKTREE_SWITCH_BLOCKED] (${safety.code}) ${safety.detail}`,
        );
        return 1;
      }
    }
    const res = await store.update((state) => {
      if (project && !state.project) state.project = project;
      if (reqRev !== undefined) {
        if (reqRev === null) delete state.requireReview;
        else state.requireReview = reqRev;
      }
      if (iso !== undefined) {
        if (iso === null) delete state.isolationMode;
        else state.isolationMode = iso;
      }
      if (goal && (flags["new-round"] || (!state.goal && role === "manager"))) {
        if (state.goal && flags["new-round"]) startRound(state, agent, goal, project);
        else {
          state.goal = goal;
          if (!state.round) state.round = 1;
          pushEvent(state, agent, "round", `${agent} set goal: ${goal}`);
        }
      }
      ensureAgent(state, agent, role);
      const policy = reviewPolicy(state);
      const isoPolicy = isolationPolicy(state);
      return {
        swarm: state.swarm,
        project: state.project,
        agent,
        role,
        goal: state.goal,
        requireReview: policy.required,
        requireReviewSource: policy.source,
        isolationMode: isoPolicy.mode,
        isolationSource: isoPolicy.source,
        runnable: countWaveRunnable(state),
        totals: snapshot(state).totals,
      };
    });
    const nameHint =
      role === "manager" && res.swarm === "default"
        ? `\n[NAMING_TIP] Avoid "default" for new swarms; prefer a short task name (e.g. --swarm "用户认证重构").`
        : "";
    emit(
      res,
      `[SWARM_JOINED] agent=${res.agent} role=${res.role} swarm=${res.swarm} project=${res.project || "-"}\nGoal: ${res.goal || "(none)"}\nRequireReview: ${res.requireReview ? `ON (${res.requireReviewSource})` : "OFF"}\nIsolation: ${res.isolationMode} (${res.isolationSource})\nTasks: ${res.totals.done}/${res.totals.tasks} done, ${res.totals.inProgress} in_progress, ${res.runnable} runnable_todo${nameHint}`,
    );
    return 0;
  }

  if (cmd === "status" || cmd === "report") {
    const state = await store.view();
    const snap = snapshot(state);
    const isoPolicy = isolationPolicy(state);
    const rawById = new Map((state.tasks || []).map((t) => [t.id, t]));
    const runnable = countWaveRunnable(state);
    const lines = [
      `Swarm "${snap.swarm}" (${snap.project || "global"}) — ${snap.totals.percent}% (${snap.totals.done}/${snap.totals.tasks} done, ${snap.totals.inProgress} moving, ${snap.totals.review} review, ${runnable} runnable, ${snap.totals.blocked} blocked) [isolation: ${isoPolicy.mode}]${snap.requireReview ? ` [require-review: ON/${snap.requireReviewSource}]` : ""}`,
      `Goal: ${snap.goal || "(none)"}`,
    ];
    if (snap.tasks.length) {
      const upCache = makeUpstreamVerifyCache(state);
      lines.push("Tasks:");
      for (const t of snap.tasks) {
        if (t.status === "cancelled") continue;
        const rawTask = rawById.get(t.id);
        const depStr = t.dependsOn.length ? ` deps:${t.dependsOn.map((d) => `#${d}`).join(",")}` : "";
        const own = t.assignee ? ` @${t.assignee}` : "";
        const wait = t.waitingOnDeps ? " (waiting deps)" : "";
        const upCheck = rawTask && t.status === "todo" && !t.waitingOnDeps ? upCache.check(rawTask) : { ok: true };
        const upWait = !upCheck.ok ? " (BLOCKED: upstream not landed in HEAD)" : "";
        const rev = t.review ? ` [review:${t.review.verdict}]` : "";
        const wt = rawTask?.worktree;
        const wtTag =
          wt?.branch && wt.status && !["merged", "cancelled"].includes(wt.status)
            ? ` [wt: ${wt.branch}]${wt.status === "conflict" ? " [CONFLICT]" : wt.status === "handover" ? " [handover]" : ""}`
            : "";
        lines.push(`  #${t.id} [${t.status}${t.status === "in_progress" ? ` ${t.progress}%` : ""}] ${t.title}${own}${depStr}${wait}${upWait}${rev}${wtTag}`);
      }
    }
    if (snap.locks.length) {
      lines.push("Locks: " + snap.locks.map((l) => `${l.path}@${l.by}`).join(", "));
    }
    if (snap.notes.length) {
      lines.push("Notes: " + snap.notes.map((n) => n.key).join(", "));
    }
    const enrichedTasks = snap.tasks.map((t) => {
      const rawTask = rawById.get(t.id);
      return {
        ...t,
        isolation: rawTask?.isolation || null,
        worktree: rawTask?.worktree || null,
        mergeCommit: rawTask?.mergeCommit || null,
      };
    });
    emit(
      {
        ...snap,
        tasks: enrichedTasks,
        isolationMode: isoPolicy.mode,
        isolationSource: isoPolicy.source,
        isolationExplicit: isoPolicy.explicit,
        runnable,
      },
      lines.join("\n"),
    );
    return 0;
  }

  if (cmd === "create") {
    const flagIsolation = parseIsolationFlag(flags, { allowAuto: false });
    let items;
    if (flags.title) {
      const deps = flags.depends
        ? String(flags.depends)
            .split(",")
            .map((x) => x.trim())
            .filter(Boolean)
            .map((x) => (/^\d+$/.test(x) ? Number(x) : x))
        : [];
      items = [
        {
          title: String(flags.title),
          description: String(flags.desc || flags.description || ""),
          assignee: flags.assignee ? String(flags.assignee) : null,
          priority: String(flags.priority || "normal"),
          depends_on: deps,
          ...(flagIsolation ? { isolation: flagIsolation } : {}),
        },
      ];
    } else {
      const raw = flags.file
        ? fs.readFileSync(String(flags.file), "utf8")
        : io.stdinText !== null
          ? io.stdinText
          : readStdin();
      const parsed = JSON.parse(raw);
      items = Array.isArray(parsed) ? parsed : parsed?.tasks;
      if (!Array.isArray(items) || !items.length) {
        throw new Error("create requires --title or non-empty JSON array / {tasks:[...]}");
      }
    }

    const res = await store.update((state) => {
      ensureAgent(state, agent || "manager", "manager");
      if (project && !state.project) state.project = project;
      const created = [];
      const batchIds = [];
      for (const spec of items) {
        if (!spec?.title) throw new Error("Each task must include a non-empty 'title'");
        let taskIso = flagIsolation || null;
        if (spec.isolation != null && String(spec.isolation).trim() !== "") {
          const cleanIso = String(spec.isolation).trim().toLowerCase();
          if (cleanIso !== "worktree" && cleanIso !== "shared") {
            throw new Error(`Invalid task isolation "${spec.isolation}". Use "worktree" or "shared".`);
          }
          taskIso = cleanIso;
        }
        const id = ++state.seq.task;
        batchIds.push(id);
        const rawDeps = spec.depends_on || spec.dependsOn || [];
        const dependsOn = rawDeps.map((d) => {
          if (typeof d === "string" && /^\$\d+$/.test(d)) {
            const idx = Number(d.slice(1)) - 1;
            if (!batchIds[idx]) throw new Error(`Invalid relative dependency ${d}`);
            return batchIds[idx];
          }
          return Number(d);
        });
        const task = {
          id,
          title: String(spec.title),
          description: String(spec.description || ""),
          priority: ["high", "normal", "low"].includes(spec.priority) ? spec.priority : "normal",
          status: "todo",
          assignee: spec.assignee ? String(spec.assignee) : null,
          dependsOn,
          createdBy: agent || "manager",
          createdAt: now(),
          updatedAt: now(),
          progress: 0,
          eta: null,
          notes: [],
          result: null,
          files: [],
          ...(taskIso ? { isolation: taskIso } : {}),
        };
        state.tasks.push(task);
        pushEvent(state, agent || "manager", "task_created", `${agent || "manager"} created #${id} "${task.title}"`);
        created.push({ id, title: task.title, dependsOn, assignee: task.assignee, isolation: task.isolation || null });
      }
      return { created, runnable: countWaveRunnable(state) };
    });
    emit(
      res,
      `[SWARM_CREATED] ${res.created.length} task(s): ${res.created.map((t) => `#${t.id}`).join(", ")} | runnable_now=${res.runnable}\nManager Stop-on-Idle: If wave dispatch is complete, STOP THIS TURN NOW (0 quota burn).`,
    );
    return 0;
  }

  if (cmd === "claim") {
    const wantedId = flags.task || flags.id ? Number(flags.task || flags.id) : null;
    const claimIsolationOverride = parseIsolationFlag(flags, { allowAuto: false, allowShorthand: true });
    const providedToken = extractClaimToken(flags);
    const allowTakeover = Boolean(flags.takeover);
    const allowMulti = Boolean(flags["allow-multi"] || flags.force);

    // If taking over a blocked worktree task from another window, safely checkpoint any dirty WIP first
    let takeoverHandoverCommit = null;
    if (allowTakeover && wantedId != null) {
      const pre = await store.view((st) => {
        const t = (st.tasks || []).find((x) => x.id === wantedId);
        return t ? { status: t.status, worktree: t.worktree ? structuredClone(t.worktree) : null, project: st.project || project } : null;
      });
      if (pre && pre.status === "blocked" && pre.worktree?.path && pre.project) {
        const cp = checkpointHandoverWorktree({
          project: pre.project,
          swarm: pre.swarm || swarm,
          taskId: wantedId,
          agent: pre.assignee || agent,
          summary: `takeover-by-${agent}`,
          worktree: pre.worktree,
        });
        if (cp?.ok && cp.commitSha) takeoverHandoverCommit = cp.commitSha;
      }
    }

    const res = await store.update((state) => {
      ensureAgent(state, agent, "worker");
      if (flags["reclaim-stale"]) returnStalledTasks(state);
      const msgs = takeUnread(state, agent);

      const busy = state.tasks.find((t) => t.assignee === agent && t.status === "in_progress");
      const policy = reviewPolicy(state);
      const boardIso = isolationPolicy(state);
      if (busy) {
        const sameTaskWanted = wantedId == null || wantedId === busy.id;
        const tokenMatches = Boolean(busy.claimToken && providedToken && providedToken === busy.claimToken);
        if (!sameTaskWanted || !tokenMatches) {
          return {
            status: "AGENT_BUSY",
            task: {
              id: busy.id,
              title: busy.title,
              claimedAt: busy.claimedAt || null,
              claimEpoch: busy.claimEpoch || 1,
            },
            assignee: agent,
            messages: msgs,
            project: state.project || project,
            swarm: state.swarm || swarm,
          };
        }
        const effectiveIsolation = claimIsolationOverride || busy.isolation || boardIso.mode;
        return {
          status: "ALREADY_IN_PROGRESS",
          task: structuredClone(busy),
          notes: state.notes,
          locks: state.locks,
          messages: msgs,
          requireReview: policy.required,
          requireReviewSource: policy.source,
          effectiveIsolation,
          boardIsolation: boardIso,
          project: state.project || project,
          swarm: state.swarm || swarm,
        };
      }

      // Hard One-Task-Per-Window enforcement for workers: prevent long-context compaction & POLICY_DECISION_DENY
      const agentRole = String(state.agents?.[agent]?.role || "worker").trim().toLowerCase();
      if (!allowMulti && agentRole === "worker") {
        const prevDone = (state.tasks || []).find((t) => t.status === "done" && t.assignee === agent);
        if (prevDone) {
          state.agents[agent].status = "offline";
          state.agents[agent].waitingUntil = null;
          return {
            status: "ONE_TASK_LIMIT",
            assignee: agent,
            completedTask: { id: prevDone.id, title: prevDone.title },
            messages: msgs,
            project: state.project || project,
            swarm: state.swarm || swarm,
          };
        }
      }

      let task = null;
      let blockedTasks = [];
      let tookOverFrom = null;
      if (wantedId) {
        task = state.tasks.find((t) => t.id === wantedId);
        if (!task) throw new Error(`No task #${wantedId}`);
        const isBlockedTakeover = allowTakeover && task.status === "blocked";
        if (task.status !== "todo" && !(task.assignee === agent && task.status === "blocked") && !isBlockedTakeover) {
          if (task.status === "blocked") {
            throw new Error(
              `Task #${wantedId} is blocked (assigned to ${task.assignee || "unassigned"}). To take it over in a fresh window, re-run with \`--takeover\` (or reset via \`swarmctl done --task ${wantedId} --status todo --force\`).`,
            );
          }
          throw new Error(`Task #${wantedId} is ${task.status}, not claimable`);
        }
        if (task.assignee && task.assignee !== agent && !isBlockedTakeover) {
          throw new Error(`Task #${wantedId} is assigned to ${task.assignee}`);
        }
        if (!depsDone(state, task)) {
          throw new Error(`Task #${wantedId} is waiting on dependencies`);
        }
        const effectiveIso = claimIsolationOverride || task.isolation || boardIso.mode;
        if (effectiveIso === "worktree") {
          const upCheck = verifyUpstreamLanded(state.project || project, state, task);
          if (!upCheck.ok) {
            state.agents[agent].status = "offline";
            state.agents[agent].waitingUntil = null;
            return {
              status: "UPSTREAM_BLOCKED",
              blockedTasks: [{ task: structuredClone(task), upstream: upCheck }],
              upstream: upCheck,
              messages: msgs,
              project: state.project || project,
              swarm: state.swarm || swarm,
            };
          }
        }
        if (isBlockedTakeover) {
          tookOverFrom = task.assignee || "unassigned";
          // Release any stale locks left by previous owner on this blocked task
          for (const [k, l] of Object.entries(state.locks || {})) {
            if (l?.taskId === task.id) delete state.locks[k];
          }
          const prevBlockerSummary = String(task.result || task.notes?.at(-1)?.text || "").trim();
          task.handover = {
            from: tookOverFrom,
            at: now(),
            summary: prevBlockerSummary || `Takeover of blocked #${task.id} from ${tookOverFrom}`,
            ...(task.worktree?.path ? { worktreePath: task.worktree.path } : {}),
            ...(takeoverHandoverCommit ? { commitSha: takeoverHandoverCommit } : {}),
          };
          task.claimHistory = Array.isArray(task.claimHistory) ? task.claimHistory : [];
          task.claimHistory.push({
            by: agent,
            from: "blocked",
            to: "in_progress",
            takeoverFrom: tookOverFrom,
            epoch: (task.claimEpoch || 0) + 1,
            at: now(),
          });
          if (task.worktree) {
            task.worktree = {
              ...task.worktree,
              status: "active",
              ...(takeoverHandoverCommit ? { lastHandoverCommit: takeoverHandoverCommit } : {}),
              handoverAt: now(),
            };
          }
          pushEvent(state, agent, "task_takeover", `${agent} took over blocked #${task.id} from ${tookOverFrom}`);
        }
      } else {
        const part = partitionRunnableTasks(state, agent, { isolationOverride: claimIsolationOverride });
        task = part.runnable[0] || null;
        blockedTasks = part.upstreamBlocked;
      }

      if (!task) {
        // Park agent cleanly as offline/idle so dashboard doesn't treat it as stalled
        state.agents[agent].status = "offline";
        state.agents[agent].waitingUntil = null;
        if (blockedTasks.length > 0) {
          return {
            status: "UPSTREAM_BLOCKED",
            blockedTasks: blockedTasks.map((b) => ({ task: structuredClone(b.task), upstream: b.upstream })),
            upstream: blockedTasks[0].upstream,
            messages: msgs,
            project: state.project || project,
            swarm: state.swarm || swarm,
          };
        }
        const totals = snapshot(state).totals;
        const waitingDeps = state.tasks.filter((t) => t.status === "todo" && !depsDone(state, t)).length;
        return { status: "IDLE", totals, waitingDeps, messages: msgs };
      }

      const prevTaskState = {
        status: task.status,
        assignee: task.assignee ?? null,
        claimedAt: task.claimedAt ?? null,
        progressAt: task.progressAt ?? null,
        updatedAt: task.updatedAt ?? null,
        progress: task.progress ?? 0,
        eta: task.eta ?? null,
        baseCommit: task.baseCommit ?? null,
        claimToken: task.claimToken ?? null,
        claimEpoch: task.claimEpoch ?? 0,
      };
      task.status = "in_progress";
      task.assignee = agent;
      task.updatedAt = task.claimedAt = task.progressAt = now();
      task.progress = 0;
      task.eta = null;
      task.baseCommit = baseCommit(state.project);
      task.claimEpoch = Math.max(0, Number(task.claimEpoch || 0)) + 1;
      task.claimToken = generateClaimToken();
      pushEvent(state, agent, "task_claimed", `${agent} claimed #${task.id} "${task.title}" (epoch=${task.claimEpoch})`);
      const effectiveIsolation = claimIsolationOverride || task.isolation || boardIso.mode;
      return {
        status: "CLAIMED",
        task: structuredClone(task),
        prevTaskState,
        notes: state.notes,
        locks: state.locks,
        messages: msgs,
        requireReview: policy.required,
        requireReviewSource: policy.source,
        effectiveIsolation,
        boardIsolation: boardIso,
        project: state.project || project,
        swarm: state.swarm || swarm,
      };
    });

    if (res.status === "ONE_TASK_LIMIT") {
      const msgBlock = formatUnreadBlock(res.messages);
      emit(
        {
          ok: false,
          code: "SWARM_ONE_TASK_LIMIT",
          assignee: res.assignee,
          completedTask: res.completedTask,
        },
        [
          `[SWARM_ONE_TASK_LIMIT] Refused to claim a second task as "${res.assignee}": this window ALREADY completed #${res.completedTask.id} ("${res.completedTask.title}").`,
          `One-Window-One-Task Iron Law: STOP THIS TURN IMMEDIATELY (0 quota burn). Do NOT claim another task in this window; a fresh clean window will pick up the next task.${msgBlock}`,
        ].join("\n"),
      );
      return 1;
    }

    if (res.status === "AGENT_BUSY") {
      const msgBlock = formatUnreadBlock(res.messages);
      emit(
        {
          ok: false,
          code: "SWARM_AGENT_BUSY",
          assignee: res.assignee,
          activeTask: res.task,
        },
        [
          `[SWARM_AGENT_BUSY] Refused to claim as "${res.assignee}": this agent identity ALREADY holds active task #${res.task.id} ("${res.task.title}", claimedAt=${res.task.claimedAt || "unknown"}, epoch=${res.task.claimEpoch}).`,
          `Two windows must NEVER share the same --agent identity or edit the same worktree concurrently.`,
          `  - If you are a NEW window: STOP THIS TURN IMMEDIATELY and use a unique fresh --agent name (never reuse an active/historical worker name).`,
          `  - If you are the SAME window resuming your own active claim: re-run with \`--claim-token <token>\` from your original \`swarmctl claim\` output.${msgBlock}`,
        ].join("\n"),
      );
      return 1;
    }

    if (res.status === "UPSTREAM_BLOCKED") {
      const msgBlock = formatUnreadBlock(res.messages);
      const blockerLines = [];
      for (const item of res.blockedTasks || []) {
        blockerLines.push(`  - Downstream task #${item.task.id} "${item.task.title}":`);
        for (const b of item.upstream?.blockers || []) {
          blockerLines.push(`      * [${b.code}] ${b.detail}`);
        }
      }
      emit(
        {
          ok: false,
          code: "SWARM_UPSTREAM_NOT_IN_HEAD",
          blockers: res.upstream?.blockers || [],
          blockedTaskIds: (res.blockedTasks || []).map((b) => b.task.id),
          detail: res.upstream?.detail || "Upstream dependencies have not landed in main HEAD.",
        },
        [
          `[SWARM_UPSTREAM_NOT_IN_HEAD] Refused to claim/cut worktree because upstream dependencies have NOT landed in main git HEAD:`,
          ...blockerLines,
          `Required remediation: land/commit the listed upstream edits on main (or finish merging upstream worktree branches) before re-claiming.${msgBlock}`,
          `ACTION REQUIRED: STOP THIS TURN IMMEDIATELY until upstream changes land in main HEAD.`,
        ].join("\n"),
      );
      return 1;
    }

    if (res.status === "IDLE") {
      const msgBlock = formatUnreadBlock(res.messages);
      emit(
        { ...res, instruction: "STOP THIS TURN IMMEDIATELY (0 quota burn). Do NOT loop or poll." },
        `[SWARM_IDLE] No runnable tasks available on "${swarm}" (${res.totals.done}/${res.totals.tasks} done, ${res.totals.inProgress} in_progress, ${res.waitingDeps} waiting_deps).${msgBlock}\nACTION REQUIRED: STOP THIS TURN IMMEDIATELY (0 quota burn). Do NOT loop, sleep, or poll.`,
      );
      return 0;
    }

    // Prepare worktree outside the board JSON file-lock critical section.
    let activeMode = res.effectiveIsolation;
    let worktreeInfo = null;
    let worktreeSkippedReason = null;
    if (activeMode === "worktree") {
      const prep = prepareTaskWorktree({
        project: res.project,
        swarm: res.swarm,
        taskId: res.task.id,
        existingWorktree: res.task.worktree || null,
      });
      if (!prep.ok) {
        if (res.status === "CLAIMED" && res.prevTaskState) {
          await store.update((state) => {
            const t = state.tasks.find((x) => x.id === res.task.id);
            if (t && t.status === "in_progress" && t.assignee === agent) {
              Object.assign(t, res.prevTaskState);
            }
          });
        }
        emit(
          { ok: false, code: "WORKTREE_PREPARE_FAILED", taskId: res.task.id, reason: prep.reason, detail: prep.detail },
          `[SWARM_WORKTREE_ERROR] Failed to prepare worktree for #${res.task.id}: ${prep.detail || prep.reason}`,
        );
        return 1;
      }
      if (prep.skipped) {
        activeMode = "shared";
        worktreeSkippedReason = prep.reason;
      } else if (prep.worktree) {
        worktreeInfo = prep.worktree;
        await store.update((state) => {
          const t = state.tasks.find((x) => x.id === res.task.id);
          if (t) {
            t.worktree = worktreeInfo;
            if (worktreeInfo.baseCommit) t.baseCommit = worktreeInfo.baseCommit;
            t.updatedAt = now();
          }
        });
        res.task.worktree = worktreeInfo;
        if (worktreeInfo.baseCommit) res.task.baseCommit = worktreeInfo.baseCommit;
      }
    }

    const outPayload = {
      ...res,
      claimToken: res.task?.claimToken || null,
      claimEpoch: res.task?.claimEpoch || 1,
      isolationMode: activeMode,
      worktree: worktreeInfo,
      worktreeSkippedReason,
    };
    const msgBlock = formatUnreadBlock(res.messages);
    const leaseBlock = res.task?.claimToken
      ? [
          ``,
          `CLAIM LEASE (REQUIRED):`,
          `  ClaimToken    : ${res.task.claimToken} (epoch=${res.task.claimEpoch || 1})`,
          `  Rule          : Pass \`--claim-token ${res.task.claimToken}\` on EVERY subsequent \`swarmctl lock\`, \`progress\`, \`unlock\`, and \`done\` command for #${res.task.id}. Never reuse another window's agent name or token; if any command returns \`[SWARM_STALE_CLAIM]\` or \`[SWARM_NOT_ASSIGNEE]\`, STOP editing immediately.`,
        ].join("\n")
      : "";
    const workspaceBlock = worktreeInfo
      ? [
          ``,
          `WORKTREE ISOLATION: ACTIVE`,
          `  WorktreePath  : ${worktreeInfo.path}`,
          `  WorktreeBranch: ${worktreeInfo.branch}`,
          `  BaseCommit    : ${worktreeInfo.baseCommit || "-"}`,
          `  Rule          : Edit, build, and run tests EXCLUSIVELY inside WorktreePath (pass WorktreePath as cwd / file prefix). Do NOT edit the main repo working tree; \`swarmctl done\` will automatically commit and merge your branch back into main.`,
        ].join("\n")
      : [
          ``,
          `WORKSPACE MODE: SHARED${worktreeSkippedReason ? ` (fallback: ${worktreeSkippedReason})` : ""}`,
          `  Rule: You share the working tree with peer workers. Acquire \`swarmctl lock\` before editing shared files, and run only scoped checks (if \`.devbox/devbox.py\` exists, use \`devbox.py lint-files\` and do NOT run repo-wide \`devbox.py check --strict\` while peers are actively editing).`,
        ].join("\n");
    const reviewBlock = res.requireReview
      ? `\nREVIEW GATE: REQUIRED (${res.requireReviewSource}) — Before \`swarmctl done --status done\`, you MUST invoke an enabled local-folder-capable external Harness (via its Skill / CLI / active protocol; NEVER built-in cloud subagents) in read-only review mode and pass \`--review PASS --review-ref <harness_session_or_job_id>\` (or \`PASS_WITH_MINOR_FIXES\` after fixing Minor items and re-running gates). Closeout without valid review credentials will be rejected (exit 1).`
      : "";
    emit(
      outPayload,
      `[SWARM_${res.status}]\n${fmtTaskBlock(res.task, res.notes, res.locks)}${leaseBlock}${workspaceBlock}${reviewBlock}${msgBlock}`,
    );
    return 0;
  }

  if (cmd === "lock") {
    if (!rest.length) throw new Error("lock requires at least one file path");
    const taskId = flags.task || flags.id ? Number(flags.task || flags.id) : null;
    const allowShared = Boolean(flags["allow-shared"] || flags.shared);
    const claimToken = extractClaimToken(flags);
    const res = await store.update((state) => {
      ensureAgent(state, agent, "worker");
      const targetTask =
        taskId != null
          ? state.tasks.find((x) => x.id === taskId)
          : state.tasks.find((x) => x.assignee === agent && x.status === "in_progress");
      if (targetTask) {
        const own = assertTaskOwnership(state, targetTask, agent, { force: Boolean(flags.force), claimToken });
        if (!own.ok) return { ok: false, notAssignee: own, taskId: targetTask.id, taskTitle: targetTask.title, conflicts: [], crossBoardConflicts: [] };
      }
      const projRoot = state.project || project || null;
      const conflicts = [];
      const keys = rest.map((p) => normalizePathKey(p, projRoot)).filter(Boolean);
      for (const k of keys) {
        const cur = state.locks[k];
        if (cur && cur.by !== agent) conflicts.push(`${k} (held by ${cur.by})`);
      }
      if (conflicts.length) return { ok: false, conflicts, crossBoardConflicts: [] };

      const crossBoardConflicts = findCrossBoardActiveLocks(projRoot, state.swarm || swarm, keys);
      if (crossBoardConflicts.length && !allowShared) {
        return { ok: false, conflicts: [], crossBoardConflicts };
      }

      const sharedMap = new Map();
      for (const c of crossBoardConflicts) {
        if (!sharedMap.has(c.file)) sharedMap.set(c.file, []);
        sharedMap.get(c.file).push(`${c.swarm}/${c.by}${c.taskId != null ? `#${c.taskId}` : ""}`);
      }
      for (const k of keys) {
        const sharedWith = sharedMap.get(k);
        state.locks[k] = sharedWith
          ? { by: agent, taskId, at: now(), sharedWith }
          : { by: agent, taskId, at: now() };
        pushEvent(
          state,
          agent,
          "lock",
          sharedWith
            ? `${agent} locked ${k} (shared with ${sharedWith.join(", ")})`
            : `${agent} locked ${k}`,
        );
      }
      const msgs = takeUnread(state, agent);
      return { ok: true, locked: keys, sharedWith: crossBoardConflicts, messages: msgs };
    });
    if (!res.ok) {
      if (res.notAssignee) {
        emit(
          res,
          formatOwnershipFailure(
            res.notAssignee.code,
            {
              id: res.taskId,
              title: res.taskTitle || "",
              owner: res.notAssignee.owner,
              status: res.notAssignee.status,
              agent,
              claimEpoch: res.notAssignee.claimEpoch,
            },
            "lock files for",
          ),
        );
        return 1;
      }
      if (res.crossBoardConflicts?.length) {
        const lines = res.crossBoardConflicts.map(
          (c) => `  - ${c.file} (locked by ${c.swarm}/${c.by}${c.taskId != null ? `#${c.taskId}` : ""}, ${c.ageMin}m ago)`,
        );
        emit(
          res,
          [
            `[SWARM_LOCK_CONFLICT] Cross-board active lock conflict:`,
            ...lines,
            `Safe actions:`,
            `  1) Finish your other unlocked files first and retry \`swarmctl lock\` later; OR`,
            `  2) If both boards genuinely need disjoint edits to this shared file (e.g. shared test/index/config), re-read the latest file via \`gbatch read\`, apply minimal \`gbatch patch\` edits, and re-run \`swarmctl lock --allow-shared ...\`.`,
          ].join("\n"),
        );
      } else {
        emit(res, `[SWARM_LOCK_CONFLICT] Refused: ${res.conflicts.join(", ")}`);
      }
      return 1;
    }
    const sharedNote = res.sharedWith?.length
      ? ` (shared-override with ${res.sharedWith.map((c) => `${c.swarm}/${c.by}`).join(", ")})`
      : "";
    emit(res, `[SWARM_LOCKED] ${res.locked.join(", ")}${sharedNote}${formatUnreadBlock(res.messages)}`);
    return 0;
  }

  if (cmd === "unlock") {
    const claimToken = extractClaimToken(flags);
    const force = Boolean(flags.force);
    const res = await store.update((state) => {
      ensureAgent(state, agent, "worker");
      const wanted = rest.length
        ? new Set(rest.map((p) => normalizePathKey(p, state.project || project)))
        : null;
      const activeTask = state.tasks.find((x) => x.assignee === agent && x.status === "in_progress") || null;
      for (const [k, l] of Object.entries(state.locks)) {
        if (l.by !== agent || (wanted && !wanted.has(k))) continue;
        const linkedTask = (l.taskId != null ? state.tasks.find((x) => x.id === l.taskId) : null) || activeTask;
        if (linkedTask && linkedTask.status === "in_progress") {
          const own = assertTaskOwnership(state, linkedTask, agent, { force, claimToken });
          if (!own.ok) {
            return { ok: false, code: own.code, id: linkedTask.id, title: linkedTask.title, owner: own.owner, status: own.status, claimEpoch: own.claimEpoch, released: [] };
          }
        }
      }
      const released = [];
      for (const [k, l] of Object.entries(state.locks)) {
        if (l.by === agent && (!wanted || wanted.has(k))) {
          delete state.locks[k];
          released.push(k);
          pushEvent(state, agent, "unlock", `${agent} unlocked ${k}`);
        }
      }
      return { ok: true, released };
    });
    if (!res.ok) {
      emit(res, formatOwnershipFailure(res.code, { ...res, agent }, "unlock files for"));
      return 1;
    }
    emit(res, `[SWARM_UNLOCKED] ${res.released.length ? res.released.join(", ") : "(none)"}`);
    return 0;
  }

  if (cmd === "progress") {
    const taskId = Number(flags.task || flags.id);
    if (!taskId) throw new Error("progress requires --task <id>");
    const pct = flags.pct != null ? Number(flags.pct) : flags.progress != null ? Number(flags.progress) : null;
    const claimToken = extractClaimToken(flags);
    const res = await store.update((state) => {
      ensureAgent(state, agent, "worker");
      const t = state.tasks.find((x) => x.id === taskId);
      if (!t) throw new Error(`No task #${taskId}`);
      const own = assertTaskOwnership(state, t, agent, { force: Boolean(flags.force), claimToken });
      if (!own.ok) {
        return { ok: false, code: own.code, id: t.id, title: t.title, owner: own.owner, status: own.status, claimEpoch: own.claimEpoch };
      }
      if (pct != null && !Number.isNaN(pct)) t.progress = Math.max(0, Math.min(100, Math.round(pct)));
      if (flags.eta) t.eta = String(flags.eta);
      if (flags.note) t.notes.push({ by: agent, at: now(), text: String(flags.note) });
      t.updatedAt = t.progressAt = now();
      pushEvent(state, agent, "task_updated", `${agent} updated #${t.id} (${t.progress}%)`);
      const msgs = takeUnread(state, agent);
      return { ok: true, id: t.id, progress: t.progress, eta: t.eta, messages: msgs };
    });
    if (!res.ok) {
      emit(res, formatOwnershipFailure(res.code, { ...res, agent }, "update progress on"));
      return 1;
    }
    emit(res, `[SWARM_PROGRESS] #${res.id} ${res.progress}%${res.eta ? ` eta=${res.eta}` : ""}${formatUnreadBlock(res.messages)}`);
    return 0;
  }

  if (cmd === "done" || cmd === "update") {
    const taskId = Number(flags.task || flags.id);
    if (!taskId) throw new Error(`${cmd} requires --task <id>`);
    const nextStatus = String(flags.status || "done").trim();
    if (!["done", "review", "blocked", "todo", "cancelled"].includes(nextStatus)) {
      throw new Error(`Invalid status: ${nextStatus}`);
    }
    const summary = String(flags.summary || flags.result || flags.note || "").trim();
    const reviewVerdictRaw = flags.review != null && flags.review !== true ? String(flags.review) : "";
    const reviewRefRaw =
      flags["review-ref"] != null && flags["review-ref"] !== true
        ? String(flags["review-ref"])
        : flags.reviewer != null && flags.reviewer !== true
          ? String(flags.reviewer)
          : "";
    const broadcastText = flags.broadcast != null && flags.broadcast !== true ? String(flags.broadcast).trim() : "";
    const force = Boolean(flags.force);
    const claimToken = extractClaimToken(flags);

    // Phase 1: Validate ALREADY_DONE and mandatory --review gate BEFORE touching git!
    const preflight = await store.view((state) => {
      if (!agent) throw new Error("--agent <name> is required");
      const t = state.tasks.find((x) => x.id === taskId);
      if (!t) throw new Error(`No task #${taskId}`);
      if (t.status === "done" && !force) {
        return {
          ok: false,
          code: "ALREADY_DONE",
          id: t.id,
          assignee: t.assignee || null,
          status: t.status,
        };
      }
      const own = assertTaskOwnership(state, t, agent, { force, claimToken });
      if (!own.ok) {
        return {
          ok: false,
          code: own.code,
          id: t.id,
          title: t.title,
          owner: own.owner,
          status: own.status,
          claimEpoch: own.claimEpoch,
        };
      }
      const existingRole = state.agents[agent]?.role || "worker";
      const policy = reviewPolicy(state);
      const needsReviewGate = nextStatus === "done" && policy.required && String(existingRole).toLowerCase() !== "reviewer";
      if (reviewVerdictRaw || reviewRefRaw || needsReviewGate) {
        const check = validateReviewSubmission(reviewVerdictRaw, reviewRefRaw);
        if (!check.ok && needsReviewGate) {
          return {
            ok: false,
            code: "REVIEW_REQUIRED",
            reason: check.reason,
            id: t.id,
            title: t.title,
            policy,
          };
        }
      }
      const lockedFiles = [];
      const otherLockedFiles = [];
      for (const [k, l] of Object.entries(state.locks || {})) {
        if (l.taskId === taskId || (l.by === agent && !l.taskId)) lockedFiles.push(k);
        else otherLockedFiles.push(k);
      }
      const hasActiveSharedPeer = (state.tasks || []).some(
        (x) => x.id !== taskId && x.status === "in_progress" && !x.worktree,
      );
      return {
        ok: true,
        id: t.id,
        title: t.title,
        worktree: t.worktree ? structuredClone(t.worktree) : null,
        lockedFiles,
        otherLockedFiles,
        hasActiveSharedPeer,
        taskClaimedAt: t.claimedAt || t.createdAt || null,
        taskFiles: Array.isArray(t.files) ? [...t.files] : [],
        project: state.project || project,
        swarm: state.swarm || swarm,
      };
    });

    if (!preflight.ok && preflight.code === "ALREADY_DONE") {
      emit(
        preflight,
        `[SWARM_ALREADY_DONE] Task #${preflight.id} is already done (by ${preflight.assignee || "unknown"}); pass --force to overwrite`,
      );
      return 1;
    }

    if (!preflight.ok && ["NOT_ASSIGNEE", "CLAIM_TOKEN_REQUIRED", "STALE_CLAIM"].includes(preflight.code)) {
      emit(preflight, formatOwnershipFailure(preflight.code, { ...preflight, agent }, "modify"));
      return 1;
    }

    if (!preflight.ok && preflight.code === "REVIEW_REQUIRED") {
      emit(
        preflight,
        [
          `[SWARM_REVIEW_REQUIRED] Refused to mark #${preflight.id} "${preflight.title}" done (${preflight.reason}).`,
          `This board enforces independent read-only external Harness review before closeout (source=${preflight.policy.source}).`,
          `Required steps BEFORE re-running \`swarmctl done\`:`,
          `  1. Invoke an enabled local-folder-capable external Harness (via its Skill / CLI / active protocol; NEVER built-in cloud subagents) in read-only mode with project path, task AC, scoped files/diff, and Gate A/B exit codes.`,
          `  2. Obtain VERDICT: PASS (or if PASS_WITH_MINOR_FIXES, fix Minor items locally and re-run Gate A/B).`,
          `  3. Re-run with --review PASS --review-ref <harness_session_or_job_id> (placeholders like self/none/inline are rejected).`,
        ].join("\n"),
      );
      return 1;
    }

    // Phase 2: Worktree lifecycle outside the board JSON file lock (merges use .swarm/.merge.lock).
    let mergeRes = null;
    let handoverRes = null;
    let cancelRes = null;
    const activeWorktree =
      preflight.worktree?.path && preflight.worktree.status !== "merged" && preflight.worktree.status !== "cancelled"
        ? preflight.worktree
        : null;

    if (nextStatus === "done" && activeWorktree) {
      mergeRes = await mergeAndCleanupTaskWorktree({
        project: preflight.project,
        swarm: preflight.swarm,
        taskId,
        agent,
        title: preflight.title,
        worktree: activeWorktree,
        lockedFiles: preflight.lockedFiles,
        otherLockedFiles: preflight.otherLockedFiles,
        taskClaimedAt: preflight.taskClaimedAt,
        hasActiveSharedPeer: preflight.hasActiveSharedPeer,
        taskFiles: preflight.taskFiles,
        allowMainDirtyNoop: force,
      });
      if (!mergeRes.ok) {
        await store.update((state) => {
          ensureAgent(state, agent, "worker");
          const t = state.tasks.find((x) => x.id === taskId);
          if (t) {
            t.worktree = mergeRes.worktree || { ...(t.worktree || {}), status: mergeRes.code === "MERGE_CONFLICT" ? "conflict" : "blocked" };
            t.updatedAt = t.progressAt = now();
            t.notes.push({
              by: agent,
              at: now(),
              text: `[${mergeRes.code}] ${mergeRes.detail}`,
            });
            pushEvent(
              state,
              agent,
              "merge_blocked",
              `${agent} merge blocked on #${t.id} (${mergeRes.code})${mergeRes.conflicts?.length ? `: ${mergeRes.conflicts.join(", ")}` : ""}`,
            );
          }
        });
        const tag = mergeRes.code === "MERGE_CONFLICT" ? "SWARM_MERGE_CONFLICT" : "SWARM_MERGE_BLOCKED";
        const conflictLines = mergeRes.conflicts?.length
          ? [`Conflicting / overlapping files:`, ...mergeRes.conflicts.map((f) => `  - ${f}`)]
          : [];
        const baseBranch = mergeRes.baseBranch || activeWorktree.baseBranch || "main";
        const steps =
          mergeRes.code === "MERGE_CONFLICT"
            ? [
                `Remediation steps (inside your preserved worktree ${activeWorktree.path}):`,
                `  1. git -C "${activeWorktree.path}" merge ${baseBranch}`,
                `  2. Resolve conflicts in the listed files and re-run your scoped tests.`,
                `  3. git -C "${activeWorktree.path}" add -A && git -C "${activeWorktree.path}" commit --no-edit`,
                `  4. Re-run \`swarmctl done --agent ${agent} --task ${taskId} ...\`.`,
              ]
            : [`Detail: ${mergeRes.detail}`];
        emit(
          {
            ok: false,
            code: mergeRes.code,
            id: taskId,
            title: preflight.title,
            conflicts: mergeRes.conflicts || [],
            detail: mergeRes.detail,
            worktree: mergeRes.worktree || activeWorktree,
          },
          [
            `[${tag}] Refused to mark #${taskId} "${preflight.title}" done (${mergeRes.code}).`,
            ...conflictLines,
            ...steps,
            `Main working tree was kept clean; task #${taskId} remains in_progress with worktree and file locks preserved.`,
          ].join("\n"),
        );
        return 1;
      }
    } else if ((nextStatus === "todo" || nextStatus === "blocked") && activeWorktree) {
      handoverRes = checkpointHandoverWorktree({
        project: preflight.project,
        swarm: preflight.swarm,
        taskId,
        agent,
        summary,
        worktree: activeWorktree,
      });
      if (!handoverRes.ok && nextStatus === "todo") {
        emit(
          {
            ok: false,
            code: "HANDOVER_CHECKPOINT_FAILED",
            id: taskId,
            detail: handoverRes.detail,
            worktree: handoverRes.worktree || activeWorktree,
          },
          `[SWARM_HANDOVER_FAILED] Could not checkpoint worktree for #${taskId}: ${handoverRes.detail}`,
        );
        return 1;
      }
      if (!handoverRes.ok && nextStatus === "blocked") {
        handoverRes = null;
      }
    } else if (nextStatus === "cancelled" && preflight.worktree?.path && preflight.worktree.status !== "merged") {
      cancelRes = cleanupTaskWorktree({
        project: preflight.project,
        worktree: preflight.worktree,
        deleteBranch: false,
      });
    }

    // Phase 3: Commit final board state atomically.
    const res = await store.update((state) => {
      if (!agent) throw new Error("--agent <name> is required");
      const t = state.tasks.find((x) => x.id === taskId);
      if (!t) throw new Error(`No task #${taskId}`);
      if (t.status === "done" && !force) {
        return {
          ok: false,
          code: "ALREADY_DONE",
          id: t.id,
          assignee: t.assignee || null,
          status: t.status,
        };
      }
      const own = assertTaskOwnership(state, t, agent, { force, claimToken });
      if (!own.ok) {
        return {
          ok: false,
          code: own.code,
          id: t.id,
          title: t.title,
          owner: own.owner,
          status: own.status,
          claimEpoch: own.claimEpoch,
        };
      }
      const a = ensureAgent(state, agent, "worker");
      const policy = reviewPolicy(state);
      const needsReviewGate = nextStatus === "done" && policy.required && String(a.role || "worker").toLowerCase() !== "reviewer";
      let validatedReview = null;
      if (reviewVerdictRaw || reviewRefRaw || needsReviewGate) {
        const check = validateReviewSubmission(reviewVerdictRaw, reviewRefRaw);
        if (!check.ok && needsReviewGate) {
          return {
            ok: false,
            code: "REVIEW_REQUIRED",
            reason: check.reason,
            id: t.id,
            title: t.title,
            policy,
          };
        }
        if (check.ok) {
          validatedReview = { verdict: check.verdict, ref: check.ref, by: agent, at: now() };
        }
      }

      const prevStatus = t.status;
      const prevEpoch = Number(t.claimEpoch || 0);
      t.status = nextStatus;
      t.updatedAt = t.progressAt = now();
      delete t.claimToken;
      t.lastClosedAt = t.updatedAt;
      t.lastClosedBy = agent;
      t.lastClosedStatus = nextStatus;
      if (prevStatus === "blocked" && nextStatus === "todo") {
        t.reopenedAt = t.updatedAt;
      }
      if (nextStatus === "blocked" || nextStatus === "todo") {
        t.claimHistory = [
          ...(Array.isArray(t.claimHistory) ? t.claimHistory : []),
          { by: agent, from: prevStatus, to: nextStatus, epoch: prevEpoch, at: t.updatedAt },
        ].slice(-10);
      }
      if (nextStatus === "done") t.progress = 100;
      if (nextStatus === "todo") t.assignee = null;
      if (nextStatus === "done" || nextStatus === "cancelled") {
        delete t.handover;
      }
      if (validatedReview) t.review = validatedReview;
      if (summary) {
        if (nextStatus === "done" || nextStatus === "review") t.result = summary;
        else t.notes.push({ by: agent, at: now(), text: summary });
      }
      if (mergeRes?.ok) {
        t.mergeCommit = mergeRes.mergeCommit || null;
        t.worktree = mergeRes.worktree;
        delete t.landedInHead;
        delete t.uncommittedFiles;
        if (Array.isArray(mergeRes.files) && mergeRes.files.length > 0) {
          t.files = mergeRes.files;
        } else if (!Array.isArray(t.files)) {
          t.files = [];
        }
      } else if (handoverRes?.worktree) {
        t.worktree = handoverRes.worktree;
        if (handoverRes.committed && handoverRes.commitSha) {
          t.notes.push({
            by: agent,
            at: now(),
            text: `WIP handover committed on ${handoverRes.worktree.branch} (${handoverRes.commitSha.slice(0, 8)}).`,
          });
        }
      } else if (cancelRes) {
        t.worktree = { ...(t.worktree || {}), status: "cancelled", cleanedAt: now() };
      } else if (nextStatus === "done" || nextStatus === "review") {
        const detected = changedFiles(state, t).filter((f) => !isEphemeralDirtyPath(f));
        if (detected.length > 0 || !Array.isArray(t.files) || t.files.length === 0) {
          t.files = detected;
        }
        const projRoot = state.project || project;
        if (nextStatus === "done" && isGitRepoWithHead(projRoot).ok) {
          const dirtyMain = listMainDirtyFiles(projRoot);
          const ownNorm = (t.files || []).map((f) => normalizeRepoRelPath(f, projRoot)).filter(Boolean);
          const taskDirty = dirtyMain.filter((mf) => ownNorm.some((tf) => pathsOverlap(mf, tf)));
          if (taskDirty.length > 0) {
            t.landedInHead = false;
            t.uncommittedFiles = taskDirty;
          } else {
            t.landedInHead = true;
            delete t.uncommittedFiles;
          }
        }
      }
      if ((nextStatus === "todo" || nextStatus === "blocked") && (summary || handoverRes?.worktree)) {
        t.handover = {
          from: agent,
          at: now(),
          summary: (summary || `WIP handover on ${handoverRes?.worktree?.branch || "worktree"}`).slice(0, 1500),
          worktreePath: handoverRes?.worktree?.path || t.worktree?.path || null,
          commitSha: handoverRes?.commitSha || t.worktree?.lastCheckpointSha || null,
        };
      }
      // Auto-release agent's locks on completion / block / return
      const released = [];
      for (const [k, l] of Object.entries(state.locks)) {
        if (l.by === agent && (!l.taskId || l.taskId === taskId)) {
          delete state.locks[k];
          released.push(k);
        }
      }
      const evType = nextStatus === "done" ? "task_done" : nextStatus === "review" ? "task_review" : nextStatus === "blocked" ? "task_blocked" : "task_todo";
      const mergeEv = mergeRes?.mergeCommit ? ` [merged=${mergeRes.mergeCommit.slice(0, 8)}]` : "";
      pushEvent(
        state,
        agent,
        evType,
        `${agent} marked #${t.id} ${nextStatus}${validatedReview ? ` [${validatedReview.verdict}]` : ""}${mergeEv}${summary ? `: ${summary.slice(0, 120)}` : ""}`,
      );

      // Post explicit peer broadcast (--broadcast) or automatic handoff/blocker message into Conversations
      const autoMsgText =
        broadcastText ||
        (nextStatus === "todo" && summary
          ? `[接力 #${t.id}] ${summary.slice(0, 1200)}`
          : nextStatus === "blocked" && summary
            ? `[阻塞 #${t.id}] ${summary.slice(0, 800)}`
            : "");
      let broadcastedId = null;
      if (autoMsgText) {
        const msgId = ++state.seq.message;
        state.messages.push({
          id: msgId,
          from: agent,
          to: "*",
          content: autoMsgText,
          at: now(),
          needsReply: false,
          replyTo: null,
          repliedBy: [],
        });
        pushEvent(state, agent, "message", `${agent} -> all: ${autoMsgText.slice(0, 100)}`);
        broadcastedId = msgId;
      }

      const msgs = takeUnread(state, agent);
      const nextRunnable = runnableTasks(state, agent).length;
      if (nextRunnable === 0 || nextStatus === "todo") {
        state.agents[agent].status = "offline";
      }
      return {
        ok: true,
        id: t.id,
        status: nextStatus,
        review: validatedReview,
        mergeCommit: mergeRes?.mergeCommit || null,
        files: t.files || [],
        uncommittedFiles: Array.isArray(t.uncommittedFiles) ? t.uncommittedFiles : [],
        worktree: t.worktree || null,
        handoverCommit: handoverRes?.commitSha || null,
        broadcastedId,
        messages: msgs,
        releasedLocks: released,
        nextRunnable,
        totals: snapshot(state).totals,
      };
    });

    if (!res.ok && res.code === "ALREADY_DONE") {
      emit(
        res,
        `[SWARM_ALREADY_DONE] Task #${res.id} is already done (by ${res.assignee || "unknown"}); pass --force to overwrite`,
      );
      return 1;
    }

    if (!res.ok && ["NOT_ASSIGNEE", "CLAIM_TOKEN_REQUIRED", "STALE_CLAIM"].includes(res.code)) {
      emit(res, formatOwnershipFailure(res.code, { ...res, agent }, "modify"));
      return 1;
    }

    if (!res.ok && res.code === "REVIEW_REQUIRED") {
      emit(
        res,
        [
          `[SWARM_REVIEW_REQUIRED] Refused to mark #${res.id} "${res.title}" done (${res.reason}).`,
          `This board enforces independent read-only external Harness review before closeout (source=${res.policy.source}).`,
          `Required steps BEFORE re-running \`swarmctl done\`:`,
          `  1. Invoke an enabled local-folder-capable external Harness (via its Skill / CLI / active protocol; NEVER built-in cloud subagents) in read-only mode with project path, task AC, scoped files/diff, and Gate A/B exit codes.`,
          `  2. Obtain VERDICT: PASS (or if PASS_WITH_MINOR_FIXES, fix Minor items locally and re-run Gate A/B).`,
          `  3. Re-run with --review PASS --review-ref <harness_session_or_job_id> (placeholders like self/none/inline are rejected).`,
        ].join("\n"),
      );
      return 1;
    }

    const nextHint =
      res.status === "todo"
        ? `HANDOFF_REQUEUED -> STOP THIS TURN IMMEDIATELY so a fresh clean window can claim #${res.id}.`
        : res.nextRunnable > 0
          ? `NEXT_RUNNABLE=${res.nextRunnable} | ONE_TASK_DONE -> STOP THIS TURN IMMEDIATELY (0 quota burn). Do NOT call 'swarmctl claim' again in this window; a fresh clean window will pick up the next task.`
          : `NEXT_RUNNABLE=0 | ONE_TASK_DONE -> STOP THIS TURN IMMEDIATELY (0 quota burn). Do NOT poll or call \`swarmctl finish\` (manager only).`;
    const revTag = res.review ? ` [review:${res.review.verdict} ref=${res.review.ref}]` : "";
    const mergeTag = res.mergeCommit ? ` [merged=${res.mergeCommit.slice(0, 8)}]` : "";
    const msgTag = res.broadcastedId ? ` [broadcast:#${res.broadcastedId}]` : "";
    const uncommittedWarn =
      res.uncommittedFiles?.length > 0
        ? `\n[UNCOMMITTED_IN_MAIN] Shared task #${res.id} left uncommitted file(s) in main repo: ${res.uncommittedFiles.join(", ")}. Downstream worktree tasks depending on #${res.id} remain blocked until committed to main HEAD.`
        : "";
    emit(
      res,
      `[SWARM_${res.status.toUpperCase()}] #${res.id}${revTag}${mergeTag}${msgTag} (${res.totals.done}/${res.totals.tasks} done) | unlocked=${res.releasedLocks.length}${uncommittedWarn}\n${nextHint}${formatUnreadBlock(res.messages)}`,
    );
    return 0;
  }

  if (cmd === "note-set") {
    const key = String(flags.key || "").trim();
    if (!key) throw new Error("note-set requires --key <k>");
    const value = flags.value != null
      ? String(flags.value)
      : flags.file
        ? fs.readFileSync(String(flags.file), "utf8")
        : io.stdinText !== null
          ? io.stdinText
          : readStdin();
    await store.update((state) => {
      ensureAgent(state, agent || "manager", "manager");
      state.notes[key] = { value, by: agent || "manager", at: now() };
      pushEvent(state, agent || "manager", "note", `${agent || "manager"} updated note "${key}"`);
    });
    emit({ ok: true, key, bytes: Buffer.byteLength(value, "utf8") }, `[SWARM_NOTE_SET] key=${key} (${Buffer.byteLength(value, "utf8")}B)`);
    return 0;
  }

  if (cmd === "note-get") {
    const state = await store.view();
    if (flags.key) {
      const n = state.notes[String(flags.key)];
      if (!n) {
        emit({ key: flags.key, found: false }, `[SWARM_NOTE_MISSING] ${flags.key}`);
        return 1;
      }
      emit({ key: flags.key, ...n }, `=== note: ${flags.key} (by ${n.by}) ===\n${n.value}`);
      return 0;
    }
    const keys = Object.keys(state.notes || {});
    const txt = keys.length
      ? keys.map((k) => `=== note: ${k} (by ${state.notes[k].by}) ===\n${state.notes[k].value}`).join("\n\n")
      : "(no shared notes)";
    emit({ notes: state.notes }, txt);
    return 0;
  }

  if (cmd === "msg") {
    const toRaw = String(flags.to || "*").trim();
    const content = String(flags.text || "").trim();
    if (!content) throw new Error("msg requires --text '...'");
    const to = toRaw === "*" || toRaw === "all" ? "*" : toRaw.split(",").map((x) => x.trim()).filter(Boolean);
    const res = await store.update((state) => {
      ensureAgent(state, agent, "worker");
      const id = ++state.seq.message;
      const m = {
        id,
        from: agent,
        to,
        content,
        at: now(),
        needsReply: Boolean(flags["needs-reply"]),
        replyTo: flags["reply-to"] ? Number(flags["reply-to"]) : null,
        repliedBy: [],
      };
      if (m.replyTo) {
        const orig = state.messages.find((x) => x.id === m.replyTo);
        if (orig && !orig.repliedBy.includes(agent)) orig.repliedBy.push(agent);
      }
      state.messages.push(m);
      pushEvent(state, agent, "message", `${agent} -> ${Array.isArray(to) ? to.join(",") : "all"}: ${content.slice(0, 100)}`);
      return m;
    });
    emit(res, `[SWARM_MSG_SENT] #${res.id} -> ${Array.isArray(res.to) ? res.to.join(",") : "all"}`);
    return 0;
  }

  if (cmd === "inbox") {
    const res = await store.update((state) => {
      ensureAgent(state, agent, "worker");
      const msgs = takeUnread(state, agent);
      return { messages: msgs, runnable: runnableTasks(state, agent).length };
    });
    const txt = res.messages.length
      ? res.messages.map((m) => `#${m.id} [${m.from} -> ${Array.isArray(m.to) ? m.to.join(",") : "all"}]: ${m.content}`).join("\n")
      : "(no unread messages)";
    emit(res, `[SWARM_INBOX] unread=${res.messages.length} runnable=${res.runnable}\n${txt}`);
    return 0;
  }

  if (cmd === "finish") {
    const summary = String(flags.summary || "").trim();
    const force = Boolean(flags.force);
    const caller = agent || "manager";
    const res = await store.update((state) => {
      const existing = state.agents[caller];
      const existingRole = String(existing?.role || "").trim().toLowerCase();
      const looksLikeNonManagerName = /(?:^|[-_])(?:w\d+|worker(?:[-_]?\d+)?|reviewer(?:[-_]?\d+)?)$/i.test(caller);
      const isAssignedNonManager =
        !existingRole &&
        !/manager|boss|lead|coord|closeout/i.test(caller) &&
        (state.tasks || []).some((t) => t.assignee === caller);
      if ((existingRole && existingRole !== "manager") || (!existingRole && (looksLikeNonManagerName || isAssignedNonManager))) {
        return {
          ok: false,
          reason: "non_manager_forbidden",
          caller,
          role: existingRole || (/(?:^|[-_])reviewer(?:[-_]?\d+)?$/i.test(caller) ? "reviewer" : "worker"),
          openTasks: [],
        };
      }

      const openTasks = (state.tasks || []).filter(
        (t) => !["done", "cancelled"].includes(String(t.status || "").toLowerCase()),
      );
      if (openTasks.length > 0 && !force) {
        return {
          ok: false,
          reason: "open_tasks_remaining",
          caller,
          role: existingRole || "manager",
          openTasks: openTasks.map((t) => ({
            id: t.id,
            status: t.status,
            assignee: t.assignee || null,
            title: t.title,
          })),
        };
      }

      ensureAgent(state, caller, "manager");
      state.finishedAt = now();
      state.agents[caller].status = "offline";
      pushEvent(
        state,
        caller,
        "finish",
        `${caller} finished swarm${force && openTasks.length ? ` (--force with ${openTasks.length} open)` : ""}${summary ? `: ${summary}` : ""}`,
      );
      return {
        ok: true,
        finishedAt: state.finishedAt,
        forced: force && openTasks.length > 0,
        openCount: openTasks.length,
        totals: snapshot(state).totals,
      };
    });
    if (!res.ok) {
      if (res.reason === "non_manager_forbidden") {
        emit(
          res,
          [
            `[SWARM_FINISH_REFUSED] Only a manager may call \`swarmctl finish\` (caller="${res.caller}", role="${res.role}").`,
            `Workers must complete individual tasks with: \`swarmctl done --agent ${res.caller} --task <id> --summary "..."\``,
            `Board state was NOT modified.`,
          ].join("\n"),
        );
      } else {
        const list = res.openTasks
          .map((t) => `  - #${t.id} [${t.status}] (${t.assignee || "unassigned"}): ${t.title}`)
          .join("\n");
        emit(
          res,
          [
            `[SWARM_FINISH_REFUSED] Cannot finish swarm while ${res.openTasks.length} task(s) are still open:`,
            list,
            `Wait for remaining tasks to reach done/cancelled, or re-run as manager with \`--force\` to close early.`,
          ].join("\n"),
        );
      }
      return 1;
    }
    emit(res, `[SWARM_FINISHED] ${res.totals.done}/${res.totals.tasks} done at ${res.finishedAt}`);
    return 0;
  }

  throw new Error(`Unknown command "${cmd}". Run 'swarmctl --help'.`);
}

if (import.meta.url === `file://${process.argv[1]}` || (process.argv[1] && fs.realpathSync(process.argv[1]) === fs.realpathSync(new URL(import.meta.url).pathname))) {
  runSwarmCtl().then(
    (code) => process.exit(code),
    (err) => {
      process.stderr.write(`[SWARMCTL_ERROR] ${err.message}\n`);
      process.exit(1);
    },
  );
}
