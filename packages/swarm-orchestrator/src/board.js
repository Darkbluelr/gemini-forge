// Board upkeep that isn't tied to one tool:
//  - which project folder a swarm is for, and starting a clean round when the goal changes,
//    so tasks and notes from the previous project never leak into the next one
//  - returning tasks held by agents that went silent, so work doesn't wait on the manager
//  - working out which files a task changed, for its result

import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { pushEvent } from "./store.js";

// A task whose holder has made no swarm call (and, with the hooks, used no tool) for this long goes back on the board.
export const REASSIGN_MS = (Number(process.env.SWARM_REASSIGN_MINUTES) || 20) * 60_000;
// Zero-MCP swarmctl workers execute autonomously via gbatch without mid-task polling heartbeats;
// give them a generous 180-minute fallback threshold and never let CLI `claim` invoke this without `--reclaim-stale`.
export const CLI_REASSIGN_MS =
  (Number(process.env.SWARM_CLI_REASSIGN_MINUTES) || Number(process.env.SWARM_REASSIGN_MINUTES) || 180) * 60_000;
// Workers post progress at least this often; past it they get a reminder, and at twice it (with the hooks)
// their other tools are paused until they post one.
export const HEARTBEAT_MS = (Number(process.env.SWARM_HEARTBEAT_MINUTES) || 5) * 60_000;

const OPEN = (t) => !["done", "cancelled"].includes(t.status);
const nowIso = () => new Date().toISOString();

export const isWaiting = (agent) => !!agent.waitingUntil && Date.parse(agent.waitingUntil) > Date.now();

/** The task this agent should post progress on now, or null. At most one reminder per heartbeat period. */
export function heartbeatDue(state, name) {
  const agent = state.agents[name];
  const task = state.tasks.find((t) => t.assignee === name && t.status === "in_progress");
  if (!agent || !task) return null;
  const since = (iso) => Date.now() - Date.parse(iso || 0);
  return since(task.progressAt || task.claimedAt || task.updatedAt) > HEARTBEAT_MS && since(agent.heartbeatAskedAt) > HEARTBEAT_MS ? task : null;
}

/** The task this agent has gone far too long without reporting on (twice the heartbeat), or null. */
export function progressOverdue(state, name) {
  const task = state.tasks.find((t) => t.assignee === name && t.status === "in_progress");
  if (!task) return null;
  return Date.now() - Date.parse(task.progressAt || task.claimedAt || task.updatedAt) > 2 * HEARTBEAT_MS ? task : null;
}

export const progressRequiredText = (task) =>
  `PROGRESS UPDATE REQUIRED: nothing posted on #${task.id} "${task.title}" for over ${Math.round((2 * HEARTBEAT_MS) / 60_000)} minutes, so your other tools are paused until you post one. It takes one call: task_update(task_id=${task.id}, progress=<0-100>, eta="<time left>", note="what you've done and what's next"). Then carry on.`;

/** One entry in a task's activity trail: what the agent just did, e.g. { tool: "Edit", target: "src/app.css" }. */
export function actionOf(tool, args = {}) {
  const target = args.file_path || args.path || args.filePath || args.TargetFile || args.command || args.CommandLine || args.pattern || args.url || args.query || "";
  return { tool: String(tool), target: String(target).replace(/\s+/g, " ").slice(0, 120) };
}

export const heartbeatText = (task) =>
  `PROGRESS CHECK: no update on #${task.id} "${task.title}" for over ${Math.round(HEARTBEAT_MS / 60_000)} minutes. Post one now so the team and the user can see where it stands: task_update(task_id=${task.id}, progress=<0-100>, eta="<time left>", note="what's done"). Then carry on.`;

/** An absolute, slash-separated project path for display; null if none given. */
export function projectPath(p) {
  return p ? path.resolve(String(p)).replace(/\\/g, "/").replace(/\/+$/, "") : null;
}

export function sameProject(a, b) {
  const key = (p) => (process.platform === "win32" ? p.toLowerCase() : p);
  return !a || !b || key(projectPath(a)) === key(projectPath(b));
}

/** Close the previous round: cancel its open tasks, archive its notes, drop locks and owed replies. */
export function startRound(state, by, goal, project) {
  const at = nowIso();
  const open = state.tasks.filter(OPEN);
  for (const t of open) {
    t.status = "cancelled";
    t.updatedAt = at;
    t.notes.push({ by, at, text: `Closed automatically: a new goal started (previous goal: ${state.goal || "none"}).` });
  }
  const notes = Object.keys(state.notes).length;
  if (notes) {
    state.archivedNotes = { ...(state.archivedNotes || {}), [`round ${state.round || 1}`]: state.notes };
    state.notes = {};
  }
  state.locks = {};
  for (const m of state.messages) m.needsReply = false;
  const previous = state.goal;
  state.round = (state.round || 1) + 1;
  state.goal = goal;
  if (project) state.project = project;
  delete state.finishedAt;
  pushEvent(state, by, "round", `${by} started round ${state.round}: ${goal}${open.length ? ` (closed ${open.length} open task(s) from the previous goal)` : ""}`);
  return { previous, closed: open.length, notes };
}

/**
 * Give back work held by agents that went silent: in-progress tasks go back to todo for anyone,
 * and todo tasks assigned to an agent that stopped lose their assignee. Returns what moved.
 */
export function returnStalledTasks(state) {
  const moved = [];
  for (const t of state.tasks) {
    const a = t.assignee && state.agents[t.assignee];
    if (!a || !OPEN(t)) continue;
    if (t.status !== "in_progress" && t.status !== "todo") continue;
    const quiet = Math.max(0, Date.now() - Date.parse(a.lastSeen));
    const threshold = a.client === "swarmctl" ? CLI_REASSIGN_MS : REASSIGN_MS;
    // Never let a transient offline status instantly forfeit an active in_progress task at 0-1 min.
    const gone = t.status === "in_progress" ? quiet > threshold : a.status === "offline" || quiet > threshold;
    if (!gone || isWaiting(a)) continue;
    const mins = Math.round(quiet / 60_000);
    if (t.status === "in_progress") {
      t.notes.push({ by: "swarm", at: nowIso(), text: `Returned to the board: ${a.name} was silent for ${mins} min.${t.progress ? ` It had reported ${t.progress}%.` : ""}` });
      t.status = "todo";
    }
    t.assignee = null;
    t.updatedAt = nowIso();
    for (const [p, l] of Object.entries(state.locks)) if (l.taskId === t.id) delete state.locks[p];
    moved.push({ task: t, from: a.name, mins });
  }
  for (const { task, from, mins } of moved) {
    pushEvent(state, "swarm", "task_returned", `#${task.id} ${task.title} went back on the board (${from} was silent for ${mins} min)`, { taskId: task.id });
    state.seq.message += 1;
    state.messages.push({
      id: state.seq.message,
      at: nowIso(),
      from: "swarm",
      to: [from],
      content: `#${task.id} "${task.title}" went back on the board because you were silent for ${mins} min. If you are still on it, claim it again with task_claim(task_id=${task.id}), or tell the manager.`,
      needsReply: false,
    });
  }
  return moved;
}

function git(project, ...args) {
  return execFileSync("git", ["-C", project, ...args], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 5000, windowsHide: true });
}

/** The commit a task starts from, so its changes can be found later. null outside a git repo. */
export function baseCommit(project) {
  try {
    return project ? git(project, "rev-parse", "HEAD").trim() : null;
  } catch {
    return null;
  }
}

/**
 * Files a task most likely changed: the paths it locked, plus files git sees changed since it was claimed
 * (committed since its base commit, or edited in the working tree after the claim), minus files another
 * agent holds a lock on. Several agents share one working tree, so git alone can't attribute changes.
 */
export function changedFiles(state, task) {
  if (task?.worktree?.status === "merged") {
    if (Array.isArray(task.worktree.files) && task.worktree.files.length > 0) {
      return [...new Set(task.worktree.files)].filter(Boolean).sort().slice(0, 100);
    }
    if (task.worktree.noChanges) {
      return [];
    }
    const project = state?.project;
    if (project && task.mergeCommit && task.mergeCommit !== task.baseCommit && fs.existsSync(path.join(project, ".git"))) {
      try {
        const diffOut = git(project, "-c", "core.quotepath=false", "diff", "--name-only", `${task.mergeCommit}^1`, task.mergeCommit);
        const merged = diffOut.split("\n").map((s) => s.trim()).filter(Boolean);
        if (merged.length > 0) return [...new Set(merged)].sort().slice(0, 100);
      } catch {
        // fall through to standard detection
      }
    }
  } else if (Array.isArray(task?.worktree?.files) && task.worktree.files.length > 0) {
    return [...new Set(task.worktree.files)].filter(Boolean).sort().slice(0, 100);
  }
  const own = Object.entries(state.locks).filter(([, l]) => l.taskId === task.id).map(([p]) => p);
  const found = [];
  const project = state.project;
  if (project && fs.existsSync(path.join(project, ".git"))) {
    try {
      if (task.mergeCommit && task.mergeCommit !== task.baseCommit) {
        try {
          found.push(...git(project, "-c", "core.quotepath=false", "diff", "--name-only", `${task.mergeCommit}^1`, task.mergeCommit).split("\n"));
        } catch {
          if (task.baseCommit) found.push(...git(project, "diff", "--name-only", task.baseCommit, task.mergeCommit).split("\n"));
        }
      } else if (task.baseCommit) {
        found.push(...git(project, "diff", "--name-only", task.baseCommit, "HEAD").split("\n"));
      }
      const since = Date.parse(task.claimedAt || task.createdAt) - 1000;
      for (const line of git(project, "status", "--porcelain", "-uall").split("\n")) {
        const file = line.slice(3).split(" -> ").pop()?.replace(/^"|"$/g, "");
        if (!file) continue;
        let mtime = Infinity; // deleted files count
        try {
          mtime = fs.statSync(path.join(project, file)).mtimeMs;
        } catch {
          // gone
        }
        if (mtime >= since) found.push(file);
      }
    } catch {
      // not a usable repo: fall back to the locked paths
    }
  }
  const othersLocked = Object.entries(state.locks)
    .filter(([, l]) => l.taskId !== task.id)
    .map(([p]) => p);
  const covered = (f) => othersLocked.some((p) => f === p || f.startsWith(`${p}/`));
  return [...new Set([...own, ...found])].filter((f) => f && !covered(f)).sort().slice(0, 100);
}

export const ISOLATION_MODES = ["worktree", "shared"];

/**
 * Resolve board workspace isolation mode.
 * Default (when state.isolationMode is unset): "worktree" (git repos get per-task worktree isolation;
 * non-git directories fall back gracefully to shared).
 * Returns { mode: "worktree" | "shared", source: "explicit" | "default", explicit: "worktree" | "shared" | null }.
 */
export function isolationPolicy(state) {
  const raw = typeof state?.isolationMode === "string" ? state.isolationMode.trim().toLowerCase() : "";
  if (raw === "worktree" || raw === "shared") {
    return { mode: raw, source: "explicit", explicit: raw };
  }
  return { mode: "worktree", source: "default", explicit: null };
}

export function isWorktreeIsolation(state) {
  return isolationPolicy(state).mode === "worktree";
}

export const REVIEW_VERDICTS = ["PASS", "PASS_WITH_MINOR_FIXES"];

const NOTE_REVIEW_HINT_RE =
  /require_external_review|external_harness_review|harness_review|外部Harness审查|外部独立审查|require_subagent_review|subagent_review_required|read-only subagent review|只读子代理审查|独立只读审查|独立审查/i;

const INVALID_REVIEW_REF_RE =
  /^(?:self|none|null|n\/a|na|skip|skipped|inline|local|manual|todo|tbd|fake|dummy|ok|pass|true|yes|myself|me|-+|_+)$/i;

/**
 * Resolve whether independent read-only external Harness review is enforced before `done`.
 * Explicit board toggle (`state.requireReview === true|false`) always takes precedence;
 * when unset, falls back to detecting review directives in shared board notes.
 */
export function reviewPolicy(state) {
  if (typeof state?.requireReview === "boolean") {
    return {
      required: state.requireReview,
      source: "explicit",
      explicit: state.requireReview,
    };
  }
  const notes = state?.notes || {};
  for (const [k, entry] of Object.entries(notes)) {
    const val = typeof entry === "string" ? entry : String(entry?.value || "");
    if (NOTE_REVIEW_HINT_RE.test(k) || NOTE_REVIEW_HINT_RE.test(val)) {
      return { required: true, source: "notes", explicit: null };
    }
  }
  return { required: false, source: "default", explicit: null };
}

export function isReviewRequired(state) {
  return reviewPolicy(state).required;
}

export function validateReviewSubmission(verdictRaw, refRaw) {
  const verdict = String(verdictRaw || "").trim().toUpperCase();
  if (!REVIEW_VERDICTS.includes(verdict)) {
    return {
      ok: false,
      reason: verdict
        ? `Invalid --review verdict "${verdict}". Must be PASS or PASS_WITH_MINOR_FIXES.`
        : "Missing --review <PASS|PASS_WITH_MINOR_FIXES>.",
    };
  }
  const ref = String(refRaw || "").trim();
  if (ref.length < 3 || INVALID_REVIEW_REF_RE.test(ref)) {
    return {
      ok: false,
      reason:
        "Missing valid --review-ref <harness_session_or_job_id> (self/none/inline placeholders are rejected).",
    };
  }
  return { ok: true, verdict, ref };
}
