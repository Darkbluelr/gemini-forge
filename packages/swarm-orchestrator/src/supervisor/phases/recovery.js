// Phase A: Interrupted / stalled in_progress task recovery & fresh-window handover helpers.

import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { pushEvent } from "../../store.js";
import { isReviewRequired, isolationPolicy } from "../../board.js";
import { buildWorkerLaunchPrompt } from "../../launcher.js";
import { checkpointHandoverWorktree } from "../../worktree.js";
import { readRecentReservations, recordRecentReservations } from "../../launch_cli.js";
import * as supervisorConstants from "../constants.js";
import { boardKey } from "../case_store.js";
import * as sidebarMatcher from "../sidebar_matcher.js";
import * as boardPolicy from "../board_policy.js";
import * as taskDiagnostics from "../task_diagnostics.js";

const MAX_CALLBACK_RECOVERIES_PER_TASK = Number(supervisorConstants.MAX_CALLBACK_RECOVERIES_PER_TASK) || 6;
const MAX_CONSECUTIVE_DEFERS_PER_TASK = Number(supervisorConstants.MAX_CONSECUTIVE_DEFERS_PER_TASK) || 3;
const WORKSPACE_ACTIVE_WINDOW_MS = 15 * 60_000;
const SKIP_WALK_DIRS = new Set([".git", "node_modules", ".venv", "venv", "__pycache__", "target", "dist", ".next", ".swarm"]);

let cachedPsSnapshot = { at: 0, text: "" };

function listLiveOsProcesses() {
  const now = Date.now();
  if (now - cachedPsSnapshot.at < 5000 && cachedPsSnapshot.text) {
    return cachedPsSnapshot.text;
  }
  try {
    const out = execFileSync("ps", ["-axo", "pid=,command="], { encoding: "utf8", timeout: 1500 });
    cachedPsSnapshot = { at: now, text: out };
    return out;
  } catch {
    return "";
  }
}

function findActiveWorktreeProcess(worktreePath, { listProcessesFn = null } = {}) {
  if (!worktreePath || !fs.existsSync(worktreePath)) return null;
  const resolved = path.resolve(String(worktreePath)).replace(/\\/g, "/").replace(/\/+$/, "");
  if (resolved.length < 8) return null;
  const wtSegmentMatch = resolved.match(/\.swarm\/worktrees\/([^/]+)$/);
  const wtSegment = wtSegmentMatch ? `.swarm/worktrees/${wtSegmentMatch[1]}` : null;
  const raw = typeof listProcessesFn === "function" ? String(listProcessesFn() || "") : listLiveOsProcesses();
  if (!raw.trim()) return null;
  for (const line of raw.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    const sp = trimmed.search(/\s+/);
    if (sp <= 0) continue;
    const pid = Number(trimmed.slice(0, sp));
    const cmd = trimmed.slice(sp).trim();
    if (!pid || pid === process.pid) continue;
    if (cmd.includes("MacAXAutoClicker") || cmd.includes("GeminiAXBridge") || cmd.includes("index.js dashboard")) continue;
    const normCmd = cmd.replace(/\\/g, "/");
    if (normCmd.includes(resolved) || (wtSegment && normCmd.includes(wtSegment))) {
      const exeName = path.basename(cmd.split(/\s+/)[0] || "proc");
      return { pid, command: exeName };
    }
  }
  return null;
}

function newestMtimeInDir(rootDir, { maxDepth = 4, maxEntries = 300, cutoffMs = 0 } = {}) {
  if (!rootDir || !fs.existsSync(rootDir)) return null;
  let newestMs = 0;
  let newestPath = null;
  let seen = 0;
  const stack = [{ dir: rootDir, depth: 0 }];
  while (stack.length > 0 && seen < maxEntries) {
    const { dir, depth } = stack.pop();
    let entries;
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const ent of entries) {
      if (seen >= maxEntries) break;
      seen++;
      if (ent.isDirectory()) {
        if (depth < maxDepth && !SKIP_WALK_DIRS.has(ent.name)) {
          stack.push({ dir: path.join(dir, ent.name), depth: depth + 1 });
        }
        continue;
      }
      if (!ent.isFile()) continue;
      const full = path.join(dir, ent.name);
      try {
        const st = fs.statSync(full);
        if (st.mtimeMs > newestMs) {
          newestMs = st.mtimeMs;
          newestPath = path.relative(rootDir, full) || ent.name;
          if (cutoffMs > 0 && newestMs >= cutoffMs) {
            return { newestMs, newestPath };
          }
        }
      } catch {
        // ignore vanished temp file
      }
    }
  }
  return newestMs > 0 ? { newestMs, newestPath } : null;
}

function hasRecentWorkspaceActivity(project, state, task, nowMs, { windowMs = WORKSPACE_ACTIVE_WINDOW_MS, listProcessesFn = null } = {}) {
  const cutoffMs = nowMs - windowMs;
  if (task?.worktree?.path) {
    const activeProc = findActiveWorktreeProcess(task.worktree.path, { listProcessesFn });
    if (activeProc) {
      return {
        active: true,
        ageMin: 0,
        sample: `process:${activeProc.command} (pid ${activeProc.pid})`,
      };
    }
    const wtHit = newestMtimeInDir(task.worktree.path, { cutoffMs });
    if (wtHit && wtHit.newestMs >= cutoffMs) {
      return {
        active: true,
        ageMin: Math.max(0, Math.round((nowMs - wtHit.newestMs) / 60_000)),
        sample: wtHit.newestPath,
      };
    }
  }
  const baseRoot = task?.worktree?.path || project;
  if (baseRoot && state?.locks && typeof state.locks === "object") {
    for (const [lockPath, lockInfo] of Object.entries(state.locks)) {
      if (!lockInfo) continue;
      if (lockInfo.taskId !== task?.id && lockInfo.by !== task?.assignee) continue;
      const full = path.isAbsolute(lockPath) ? lockPath : path.join(baseRoot, lockPath);
      try {
        const st = fs.statSync(full);
        if (st.mtimeMs >= cutoffMs) {
          return {
            active: true,
            ageMin: Math.max(0, Math.round((nowMs - st.mtimeMs) / 60_000)),
            sample: lockPath,
          };
        }
      } catch {
        // file may not exist on disk
      }
    }
  }
  return { active: false, ageMin: null, sample: null };
}

function parseMs(val) {
  if (!val) return 0;
  const ms = typeof val === "number" ? val : Date.parse(String(val));
  return Number.isFinite(ms) && ms > 0 ? ms : 0;
}

function taskLastMovedMs(task, state) {
  const agent = task?.assignee && state?.agents ? state.agents[task.assignee] : null;
  return Math.max(
    parseMs(task?.progressAt),
    parseMs(task?.updatedAt),
    parseMs(task?.claimedAt),
    parseMs(agent?.lastSeen),
  );
}

function isTimeoutFailure(res) {
  const code = String(res?.code || res?.error || "").toUpperCase();
  if (code === "LAUNCHER_TIMEOUT" || code.includes("TIMEOUT")) return true;
  return /timed?\s*out/i.test(String(res?.message || ""));
}

function isBoundToOtherAgent(convMap, convId, assignee) {
  if (!convId || !convMap || typeof convMap !== "object") return false;
  const target = String(assignee || "").trim().toLowerCase();
  return Object.entries(convMap).some(
    ([ag, cid]) => cid === convId && String(ag || "").trim().toLowerCase() !== target,
  );
}

function lookupAgentKey(mapObj, assignee) {
  if (!mapObj || typeof mapObj !== "object" || !assignee) return null;
  if (Object.prototype.hasOwnProperty.call(mapObj, assignee)) return assignee;
  const target = String(assignee).trim().toLowerCase();
  for (const k of Object.keys(mapObj)) {
    if (String(k || "").trim().toLowerCase() === target) return k;
  }
  return null;
}

function getRetiredConversationSetForTask(ops, taskId) {
  const raw = ops?.retiredConversationsByTask?.[String(taskId)];
  return new Set((Array.isArray(raw) ? raw : []).map((x) => String(x || "").trim()).filter(Boolean));
}

function retireConversationForTask(ops, taskId, convId) {
  if (!ops || taskId == null || !convId) return;
  const tid = String(taskId);
  ops.retiredConversationsByTask = ops.retiredConversationsByTask || {};
  const list = Array.isArray(ops.retiredConversationsByTask[tid]) ? ops.retiredConversationsByTask[tid] : [];
  if (!list.includes(String(convId))) {
    ops.retiredConversationsByTask[tid] = [...list, String(convId)].slice(-12);
  }
}

function findPriorTaskCloseBySameAgentMs(task, state) {
  const claimedAtMs = parseMs(task?.claimedAt);
  const assigneeLow = String(task?.assignee || "").trim().toLowerCase();
  if (!claimedAtMs || !assigneeLow) return 0;
  let latestCloseMs = 0;
  const consider = (ts, by) => {
    const byLow = String(by || "").trim().toLowerCase();
    if (!byLow || byLow !== assigneeLow) return;
    const ms = parseMs(ts);
    if (ms > 0 && ms <= claimedAtMs + 5_000 && ms > latestCloseMs) {
      latestCloseMs = ms;
    }
  };
  if (Array.isArray(task?.claimHistory)) {
    for (const h of task.claimHistory) {
      if (h && (h.to === "blocked" || h.to === "todo" || h.from === "blocked")) {
        consider(h.at, h.by);
      }
    }
  }
  const taskTag = `#${task?.id}`;
  const exactTaskRe = new RegExp(`#${task.id}(?![0-9])`);
  for (const ev of state?.events || []) {
    if (!ev || !["task_blocked", "task_todo"].includes(ev.type)) continue;
    const txt = String(ev.text || "");
    if (!txt.includes(taskTag) || !exactTaskRe.test(txt)) continue;
    consider(ev.at, ev.by);
  }
  return latestCloseMs;
}

function detectStaleBoundConversation(ops, task, state, sidebarEntries = []) {
  if (!ops || !task?.assignee) return null;
  const convKey = lookupAgentKey(ops.conversationIdByAgent, task.assignee);
  if (!convKey) return null;
  const mappedId = String(ops.conversationIdByAgent[convKey] || "").trim();
  if (!mappedId) return null;

  const retiredSet = getRetiredConversationSetForTask(ops, task.id);
  if (retiredSet.has(mappedId)) {
    return { reason: "retired_for_task", convKey, mappedId };
  }

  // Never falsely retire a conversation that is actively streaming or waiting on tool approval right now
  const liveMappedEntry = Array.isArray(sidebarEntries)
    ? sidebarEntries.find((e) => e?.id === mappedId) || null
    : null;
  if (liveMappedEntry?.is_in_progress || liveMappedEntry?.is_flagged) {
    return null;
  }

  const boundKey = lookupAgentKey(ops.conversationBoundAtByAgent, task.assignee);
  let boundAt = boundKey ? Number(ops.conversationBoundAtByAgent[boundKey] || 0) : 0;
  if (!boundAt && Array.isArray(ops.pendingLaunches)) {
    const assigneeLow = String(task.assignee || "").trim().toLowerCase();
    for (const p of ops.pendingLaunches) {
      if (
        p?.conversationId === mappedId &&
        String(p?.name || "").trim().toLowerCase() === assigneeLow &&
        typeof p.at === "number" &&
        p.at > boundAt
      ) {
        boundAt = p.at;
      }
    }
  }

  // Only consider a binding stale when THIS SAME agent previously closed/blocked THIS SAME task,
  // AND we have a real recorded boundAt timestamp strictly predating that close!
  // Never treat legacy ops with missing boundAt (0) or closes by OTHER agents (e.g. w2 handing off to w1)
  // as stale, and never penalize a healthy multi-task worker whose boundAt predates its 2nd task's claimedAt.
  const claimedAtMs = parseMs(task?.claimedAt);
  const priorCloseBySameAgentMs = findPriorTaskCloseBySameAgentMs(task, state);
  if (priorCloseBySameAgentMs > 0 && claimedAtMs >= priorCloseBySameAgentMs && boundAt > 0 && boundAt < priorCloseBySameAgentMs) {
    return { reason: "bound_before_same_agent_reclaim", convKey, mappedId };
  }

  return null;
}

function persistConvMappingIfFree(ctx, proj, sw, ops, assignee, convId) {
  if (!convId || !assignee) return false;
  if (isBoundToOtherAgent(ops.conversationIdByAgent, convId, assignee)) return false;
  if (ops.conversationIdByAgent[assignee] === convId && ops.conversationBoundAtByAgent?.[assignee]) return false;
  ops.conversationIdByAgent[assignee] = convId;
  ops.conversationBoundAtByAgent = ops.conversationBoundAtByAgent || {};
  ops.conversationBoundAtByAgent[assignee] = Date.now();
  ctx.store.writeBoardOps(proj, sw, ops);
  return true;
}

function extractSidebarMatch(matchRes, assignee, convMap) {
  const entry = matchRes?.entry || null;
  const matchType = matchRes?.matchType || matchRes?.matchedBy || "none";
  const matchedBy = matchRes?.matchedBy || matchRes?.matchType || "none";
  const rawAssignee = String(assignee || "").trim();
  const mappedId = convMap?.[rawAssignee] || convMap?.[rawAssignee.toLowerCase()] || null;
  const offscreenMappedId =
    matchRes?.offscreenMappedId || (matchType === "mapped_id_offscreen" || (!entry && mappedId) ? mappedId : null);
  return { entry, matchType, matchedBy, offscreenMappedId };
}

function chatMentionsTaskOrAssignee(insp, task, sw) {
  const userLow = String(insp?.last_user_message || "").toLowerCase();
  const replyLow = String(insp?.last_assistant_reply || "").toLowerCase();
  const combined = `${userLow}\n${replyLow}`;
  const assigneeLow = String(task?.assignee || "").trim().toLowerCase();
  const swLow = String(sw || "").trim().toLowerCase();
  const titleLow = String(task?.title || "").trim().toLowerCase();
  const mentionsAssignee = Boolean(assigneeLow && combined.includes(assigneeLow));
  const mentionsTaskId = Boolean(
    task?.id != null &&
    (typeof sidebarMatcher.textMentionsTaskId === "function"
      ? sidebarMatcher.textMentionsTaskId(combined, task.id)
      : combined.includes(`#${task.id}`) || combined.includes(`--task ${task.id}`)),
  );
  const mentionsBoardAndTask = Boolean(swLow && combined.includes(swLow) && mentionsTaskId);
  const mentionsTitle = Boolean(titleLow.length >= 4 && combined.includes(titleLow));
  return mentionsAssignee || mentionsBoardAndTask || mentionsTitle;
}

export async function releaseTaskForHandover(store, taskId, reason, { reserveFor = null, handoffSummary = "" } = {}) {
  if (taskId == null || typeof store?.update !== "function") return { released: false };
  let released = false;
  let oldAssignee = null;
  let oldStatus = null;
  let oldProgressAt = null;
  let oldUpdatedAt = null;
  let oldWorktree;
  let checkpointRes = null;
  let preCheckedWorktree = false;
  const unlockedLocks = [];

  if (typeof store?.view === "function") {
    try {
      const preSnap = await store.view();
      const preTask = (preSnap?.tasks || []).find((t) => t.id === taskId);
      if (preTask && (preTask.status === "in_progress" || preTask.status === "blocked") && preTask.worktree?.path && fs.existsSync(preTask.worktree.path)) {
        preCheckedWorktree = true;
        checkpointRes = checkpointHandoverWorktree({
          project: preSnap.project || store.project || null,
          swarm: preSnap.swarm || store.swarm || "default",
          taskId,
          agent: preTask.assignee || null,
          summary: String(handoffSummary || reason || ""),
          worktree: preTask.worktree,
        });
      }
    } catch {
      // Best-effort WIP checkpoint: never block handover release
    }
  }

  try {
    await store.update((st) => {
      const task = (st.tasks || []).find((t) => t.id === taskId);
      if (!task) return;
      // Allow reserving an unassigned checkpoint `todo` task when explicitly handing over from a queued card
      if (task.status === "todo" && !task.assignee && reserveFor) {
        oldAssignee = null;
        oldStatus = "todo";
        oldProgressAt = task.progressAt ?? null;
        oldUpdatedAt = task.updatedAt ?? null;
        oldWorktree = task.worktree ? { ...task.worktree } : null;
        task.assignee = reserveFor;
        task.updatedAt = new Date().toISOString();
        pushEvent(
          st,
          "supervisor",
          "task_reserved",
          `supervisor reserved checkpoint todo #${taskId} for fresh window ${reserveFor}`,
        );
        released = true;
        return;
      }
      if (task.status !== "in_progress" && task.status !== "blocked") return;
      oldAssignee = task.assignee || null;
      oldStatus = task.status;
      oldProgressAt = task.progressAt ?? null;
      oldUpdatedAt = task.updatedAt ?? null;
      oldWorktree = task.worktree ? { ...task.worktree } : null;
      const nowIso = new Date().toISOString();

      if (task.worktree) {
        if (!preCheckedWorktree && task.worktree.path && fs.existsSync(task.worktree.path)) {
          try {
            checkpointRes = checkpointHandoverWorktree({
              project: st.project || store.project || null,
              swarm: st.swarm || store.swarm || "default",
              taskId,
              agent: oldAssignee,
              summary: String(handoffSummary || reason || ""),
              worktree: task.worktree,
            });
          } catch {
            // Best-effort WIP checkpoint: never break handover
          }
        }
        const mergedWt =
          checkpointRes?.worktree && typeof checkpointRes.worktree === "object"
            ? { ...task.worktree, ...checkpointRes.worktree }
            : { ...task.worktree };
        task.worktree = {
          ...mergedWt,
          ...(checkpointRes?.commitSha ? { lastCheckpointSha: checkpointRes.commitSha } : {}),
          status: "handover",
          handoverAt: nowIso,
        };
      }

      task.status = "todo";
      task.assignee = reserveFor || null;
      task.progressAt = null;
      delete task.claimToken;
      task.updatedAt = nowIso;
      const cleanSummary = String(handoffSummary || "").trim();
      task.handover = {
        from: oldAssignee || "previous-worker",
        at: nowIso,
        reason: String(reason || "").slice(0, 200),
        summary: (cleanSummary || String(reason || "")).slice(0, 1500),
        worktreePath: task.worktree?.path || null,
        commitSha: checkpointRes?.commitSha || task.worktree?.lastCheckpointSha || null,
      };
      if (!Array.isArray(task.notes)) task.notes = [];
      const wtTag =
        checkpointRes?.committed && checkpointRes?.commitSha
          ? `（worktree WIP 已保存 checkpoint ${String(checkpointRes.commitSha).slice(0, 7)}）`
          : task.worktree?.branch
            ? `（已保留 worktree ${task.worktree.branch} 供接力继承）`
            : "";
      const noteDetail = cleanSummary ? cleanSummary.slice(0, 600) : String(reason || "").slice(0, 140);
      task.notes.push({
        by: "supervisor",
        at: nowIso,
        text: reserveFor
          ? `原窗口 ${oldAssignee || "unknown"} 已中断/失联，Supervisor 已释放旧锁并将 #${taskId} 预留给新窗 ${reserveFor} 接力${wtTag}：${noteDetail}`
          : `原窗口 ${oldAssignee || "unknown"} 已中断/失联，Supervisor 已释放任务与文件锁交由新窗接力${wtTag}：${noteDetail}`,
      });

      // Release locks belonging to this task (or held exclusively by oldAssignee when it owns no other in_progress task)
      const oldHasOtherActive = oldAssignee
        ? (st.tasks || []).some((t) => t.id !== taskId && t.status === "in_progress" && t.assignee === oldAssignee)
        : false;
      for (const [lockPath, lockInfo] of Object.entries(st.locks || {})) {
        if (lockInfo?.taskId === taskId || (oldAssignee && !oldHasOtherActive && lockInfo?.by === oldAssignee)) {
          unlockedLocks.push([lockPath, { ...lockInfo }]);
          delete st.locks[lockPath];
        }
      }
      pushEvent(
        st,
        "supervisor",
        "task_returned",
        `supervisor returned #${taskId} from ${oldAssignee || "unknown"} to todo${reserveFor ? ` (reserved for ${reserveFor})` : ""} for handover (unlocked ${unlockedLocks.length}${task.worktree?.branch ? `, worktree=${task.worktree.branch}` : ""})`,
      );
      released = true;
    });
  } catch {
    return { released: false };
  }
  return {
    released,
    oldAssignee,
    oldStatus,
    oldProgressAt,
    oldUpdatedAt,
    oldWorktree,
    worktreeCheckpoint: checkpointRes,
    unlockedCount: unlockedLocks.length,
    unlockedLocks,
  };
}

async function rollbackHandoverReservation(store, taskId, reservedName, releaseRes) {
  if (!releaseRes?.released || taskId == null || typeof store?.update !== "function") return false;
  let rolledBack = false;
  try {
    await store.update((st) => {
      const task = (st.tasks || []).find((t) => t.id === taskId);
      if (!task || task.status !== "todo" || task.assignee !== reservedName) return;
      task.status = releaseRes.oldStatus || "in_progress";
      task.assignee = releaseRes.oldAssignee ?? null;
      task.progressAt = releaseRes.oldProgressAt ?? null;
      task.updatedAt = releaseRes.oldUpdatedAt || new Date().toISOString();
      if (releaseRes.oldWorktree !== undefined) {
        if (releaseRes.oldWorktree) task.worktree = { ...releaseRes.oldWorktree };
        else delete task.worktree;
      }
      if (!st.locks || typeof st.locks !== "object") st.locks = {};
      for (const [lockPath, lockInfo] of releaseRes.unlockedLocks || []) {
        if (!st.locks[lockPath]) {
          st.locks[lockPath] = { ...lockInfo };
        }
      }
      pushEvent(
        st,
        "supervisor",
        "task_handover_rollback",
        `supervisor rolled back #${taskId} reservation for ${reservedName} due to USER_KEYBOARD_ACTIVE`,
      );
      rolledBack = true;
    });
  } catch {
    return false;
  }
  return rolledBack;
}

async function clearHandoverReservationToTodo(store, taskId, reservedName) {
  if (taskId == null || typeof store?.update !== "function") return false;
  let cleared = false;
  try {
    await store.update((st) => {
      const task = (st.tasks || []).find((t) => t.id === taskId);
      if (!task || task.status !== "todo" || task.assignee !== reservedName) return;
      task.assignee = null;
      task.updatedAt = new Date().toISOString();
      pushEvent(
        st,
        "supervisor",
        "task_unassigned",
        `supervisor cleared failed handover reservation ${reservedName} on #${taskId} -> clean todo`,
      );
      cleared = true;
    });
  } catch {
    return false;
  }
  return cleared;
}

export async function launchHandoverWorker(
  ctx,
  {
    project,
    swarm,
    taskId,
    handoffBrief,
    reason,
    sidebarEntries = [],
    ignoreKeyboardGuard = false,
    canLaunchForeground = true,
  },
) {
  if (!canLaunchForeground && !ignoreKeyboardGuard) {
    return { ok: false, code: "USER_ACTIVE", error: "foreground_blocked" };
  }
  if (ctx.isLaunchBusyFn()) {
    return { ok: false, error: "launch_in_progress" };
  }

  ctx.setLaunchBusyFn(true);
  try {
    const store = await ctx.openStoreFn(swarm, project);
    const preState = await store.view();
    const preTask = taskId != null ? (preState.tasks || []).find((t) => t.id === taskId) || null : null;
    const proj = preState.project || project;
    const sw = preState.swarm || swarm;
    const ops = ctx.store.readBoardOps(proj, sw);
    const boardBridge = typeof ctx.resolveBoardBridgeContext === "function"
      ? ctx.resolveBoardBridgeContext(ops, sidebarEntries)
      : { targetPid: null, targetBundleId: null, targetAppPath: null, bound: false, missing: false, sidebarEntries, sidebarPartial: false };
    if (boardBridge.missing) {
      return { ok: false, skipped: "target_gemini_not_running", workerName: null, taskReleased: false, unlockedCount: 0 };
    }
    const recent = [...readRecentReservations(proj, sw), ...(ops.spawnedNames || [])];
    // Compute nextName BEFORE releasing/reserving the task so we can atomically reserve it for nextName
    const nextName = boardPolicy.nextFreshWorkerName(preState, {
      role: "worker",
      swarm: sw,
      reservedNames: recent,
      sidebarEntries: boardBridge.sidebarEntries,
      ops,
    });

    // Reserve/pre-assign task for nextName (status="todo", assignee=nextName, progressAt=null) so concurrent
    // workers cannot steal the task while the new window is booting (fixes P0-9 TOCTOU race).
    const releaseRes = await ctx._releaseTaskForHandover(store, taskId, reason, {
      reserveFor: nextName,
      handoffSummary: handoffBrief,
    });

    const res = await ctx.launchFn({
      workers: [{
        name: nextName,
        role: "worker",
        mode: "cli",
        focus: handoffBrief,
        ...(taskId != null ? { taskId } : {}),
        ...(preTask?.title ? { taskTitle: preTask.title } : {}),
      }],
      project: proj,
      swarm: sw,
      mode: "cli",
      autoSend: true,
      autoRename: false,
      returnToPreviousChat: true,
      ignoreKeyboardGuard: Boolean(ignoreKeyboardGuard),
      requireReview: isReviewRequired(preState),
      isolationMode: isolationPolicy(preState).mode,
      targetPid: boardBridge.targetPid,
      targetBundleId: boardBridge.targetBundleId,
      targetAppPath: boardBridge.targetAppPath,
    });

    const doneAt = Date.now();
    if (res.ok) {
      if (releaseRes.released && releaseRes.oldAssignee && taskId != null) {
        const oldKey = lookupAgentKey(ops.conversationIdByAgent, releaseRes.oldAssignee);
        if (oldKey && ops.conversationIdByAgent[oldKey]) {
          retireConversationForTask(ops, taskId, ops.conversationIdByAgent[oldKey]);
          delete ops.conversationIdByAgent[oldKey];
          if (ops.conversationBoundAtByAgent) delete ops.conversationBoundAtByAgent[oldKey];
        }
      }
      const convId = res.results?.[0]?.conversationId || null;
      ops.respawnCount = (ops.respawnCount || 0) + 1;
      ops.lastRespawnAt = doneAt;
      ops.spawnedNames = [...(ops.spawnedNames || []), nextName];
      if (convId) {
        ops.conversationIdByAgent[nextName] = convId;
        ops.conversationBoundAtByAgent = ops.conversationBoundAtByAgent || {};
        ops.conversationBoundAtByAgent[nextName] = doneAt;
      }
      ops.pendingLaunches = [
        ...(ops.pendingLaunches || []),
        { name: nextName, at: doneAt, conversationId: convId, role: "worker", taskId: taskId ?? null },
      ];
      ctx.store.writeBoardOps(proj, sw, ops);
      recordRecentReservations(proj, sw, [nextName]);
      if (taskId != null) ctx.store.clearCardsFor({ project: proj, swarm: sw, taskId });
      const releaseTag = releaseRes.released ? `（已预留给 ${nextName} 并释放 ${releaseRes.unlockedCount} 个旧锁）` : "";
      ctx.store.appendTimeline({
        kind: "handover",
        swarm: sw,
        taskId,
        summary: `已开新窗「${nextName}」接力 #${taskId || "?"}${releaseTag} (${reason})`,
      });
      return { ...res, workerName: nextName, taskReleased: releaseRes.released, unlockedCount: releaseRes.unlockedCount || 0 };
    }

    if (res.code === "USER_KEYBOARD_ACTIVE") {
      // Polite defer: restore original assignee/status/locks so we retry cleanly on next idle tick without stranding!
      const rolledBack = await rollbackHandoverReservation(store, taskId, nextName, releaseRes);
      if (typeof ctx._noteSkip === "function") ctx._noteSkip("user_keyboard_active");
      return { ...res, workerName: nextName, taskReleased: false, rolledBack, unlockedCount: 0 };
    }

    if (isTimeoutFailure(res)) {
      // Post-timeout ghost reconciliation: launcher may still submit prompt seconds later -> track nextName!
      const convId = res.results?.[0]?.conversationId || null;
      ops.lastRespawnAt = doneAt;
      ops.spawnedNames = [...(ops.spawnedNames || []), nextName];
      if (convId) {
        ops.conversationIdByAgent[nextName] = convId;
        ops.conversationBoundAtByAgent = ops.conversationBoundAtByAgent || {};
        ops.conversationBoundAtByAgent[nextName] = doneAt;
      }
      ops.pendingLaunches = [
        ...(ops.pendingLaunches || []),
        { name: nextName, at: doneAt, conversationId: convId, role: "worker", status: "timeout_uncertain", taskId: taskId ?? null },
      ];
      ctx.store.writeBoardOps(proj, sw, ops);
      recordRecentReservations(proj, sw, [nextName]);
      // Clear pre-assigned assignee -> clean unassigned todo so either the ghost or later wave relay can claim it
      if (releaseRes.released) {
        await clearHandoverReservationToTodo(store, taskId, nextName);
      }
      ctx.store.appendTimeline({
        kind: "warn",
        swarm: sw,
        taskId,
        summary: `接力开窗「${nextName}」超时 (${res.code || "LAUNCHER_TIMEOUT"})，已登记幽灵追踪并将 #${taskId || "?"} 设为待认领`,
      });
      return {
        ...res,
        workerName: nextName,
        ghostTracked: true,
        taskReleased: releaseRes.released,
        unlockedCount: releaseRes.unlockedCount || 0,
      };
    }

    // Other launch failure while old worker is genuinely dead -> clear pre-assignment to clean unassigned todo
    if (releaseRes.released) {
      await clearHandoverReservationToTodo(store, taskId, nextName);
    }
    return { ...res, workerName: nextName, taskReleased: releaseRes.released, unlockedCount: releaseRes.unlockedCount || 0 };
  } finally {
    ctx.setLaunchBusyFn(false);
  }
}

export async function runRecoveryPhase(
  ctx,
  {
    loadedBoards,
    sidebarEntries,
    sidebarPartial,
    sidebarByPid = null,
    nowMs,
    force,
    canLaunchForeground,
    globalActive,
  },
) {
  const maxUiActionsPerCycle = Math.max(1, Number(ctx.config.maxUiActionsPerCycle ?? 2));
  const maxNudgesPerTask = Math.max(1, Number(ctx.config.maxNudgesPerTask ?? 2));
  const cardReinspectMs = Math.max(60, Number(ctx.config.cardReinspectIntervalSec ?? 600)) * 1000;
  const maxBoardAgeHours = Number(ctx.config.maxBoardAgeHours ?? 6);

  let uiActionsTaken = 0;
  let wantedForegroundLaunch = false;
  // 1-for-1 replacement handover releases the dead worker's own slot before spawning 1 replacement (P0-6)
  const effectiveGlobalAfterRelease = Math.max(0, globalActive - 1);
  const hasHandoverSlot = effectiveGlobalAfterRelease < ctx.config.maxGlobalWorkers;

  for (const { store, state } of loadedBoards) {
    if (uiActionsTaken >= maxUiActionsPerCycle || state.finishedAt) continue;
    const proj = state.project || null;
    const sw = state.swarm || "default";
    if (!ctx.isBoardManaged(proj, sw)) continue;

    // P1-12: Respect isEligibleAutoBoard age/temp check in Phase A so ancient stale or /tmp demo boards don't waste AX calls
    const elig = boardPolicy.isEligibleAutoBoard(state, {
      nowMs,
      maxBoardAgeHours,
      ignoreTempProjects: ctx.ignoreTempProjects,
    });
    if (!elig.ok && elig.reason !== "unstarted_board") continue;

    // P1-12: Release any orphan in_progress task whose assignee is null/empty cleanly back to todo
    const orphanInProg = (state.tasks || []).filter((t) => t.status === "in_progress" && !String(t.assignee || "").trim());
    if (orphanInProg.length > 0 && typeof store?.update === "function") {
      for (const orphan of orphanInProg) {
        const rel = await ctx._releaseTaskForHandover(store, orphan.id, "任务处于 in_progress 但 assignee 为空，自动释放回 todo");
        if (rel.released) {
          orphan.status = "todo";
          orphan.assignee = null;
          orphan.progressAt = null;
          ctx.store.appendTimeline({
            kind: "orphan_release",
            swarm: sw,
            taskId: orphan.id,
            summary: `发现无归属 in_progress 任务 #${orphan.id}，已自动退回 todo 并释放 ${rel.unlockedCount || 0} 个旧锁`,
          });
        }
      }
    }
    if (!elig.ok) continue;

    const bKey = boardKey(proj, sw);
    const ops = ctx.store.readBoardOps(proj, sw);
    const boardBridge = typeof ctx.resolveBoardBridgeContext === "function"
      ? ctx.resolveBoardBridgeContext(ops, sidebarEntries, sidebarByPid)
      : { targetPid: null, targetBundleId: null, targetAppPath: null, bound: false, missing: false, sidebarEntries, sidebarPartial };
    if (boardBridge.missing) continue;
    const boardSidebarEntries = boardBridge.sidebarEntries;
    const boardSidebarPartial = boardBridge.sidebarPartial;
    const targetPid = boardBridge.targetPid;
    const allTargetPids = Array.isArray(boardBridge.allTargetPids) ? boardBridge.allTargetPids : [];
    const poisonedSet = new Set((ops.poisonedConversations || []).map((x) => x.toLowerCase()));
    const knownWorkers = boardPolicy.getKnownWorkers(state);
    const boardHasStreamingChat = sidebarMatcher.sidebarHasStreamingForBoard(boardSidebarEntries, state, ops, knownWorkers);
    const inProgTasks = (state.tasks || []).filter((t) => t.status === "in_progress" && String(t.assignee || "").trim());

    for (const task of inProgTasks) {
      if (uiActionsTaken >= maxUiActionsPerCycle) break;
      const trackKey = `${bKey}#${task.id}@${String(task.assignee).toLowerCase()}`;

      // P1-5: Accurate lastMovedMs across progressAt, updatedAt, claimedAt, and agent.lastSeen
      const rawLastMovedMs = taskLastMovedMs(task, state);
      let caseFile = ctx.store.readTaskCase(proj, sw, task.id);
      const lastMovedMs = Math.max(rawLastMovedMs, Number(caseFile?.lastWorkActivityAt || 0));

      // Anti-zombie binding guard: if this task was blocked/reopened/reclaimed after the agent's
      // conversationId binding was created, retire and unbind the stale old conversation so Supervisor
      // NEVER pokes an old zombie window into hijacking/resetting the live window's claim!
      const staleBind = detectStaleBoundConversation(ops, task, state, boardSidebarEntries);
      if (staleBind) {
        retireConversationForTask(ops, task.id, staleBind.mappedId);
        delete ops.conversationIdByAgent[staleBind.convKey];
        if (ops.conversationBoundAtByAgent) delete ops.conversationBoundAtByAgent[staleBind.convKey];
        ctx.store.writeBoardOps(proj, sw, ops);
        ctx.store.appendTimeline({
          kind: "unbind_stale",
          swarm: sw,
          taskId: task.id,
          summary: `检测到 #${task.id} (${task.assignee}) 存在过期会话绑定 (${staleBind.reason})，已自动解绑旧会话防错戳僵尸窗口`,
        });
      }

      const retiredTaskConvSet = getRetiredConversationSetForTask(ops, task.id);
      const activeSidebarForTask = retiredTaskConvSet.size
        ? boardSidebarEntries.filter((e) => !e?.id || !retiredTaskConvSet.has(String(e.id)))
        : boardSidebarEntries;

      const rawMatch = sidebarMatcher.matchSidebarForAssignee(activeSidebarForTask, task.assignee, ops.conversationIdByAgent);
      let { entry, matchType, matchedBy, offscreenMappedId } = extractSidebarMatch(rawMatch, task.assignee, ops.conversationIdByAgent);
      if (entry?.id && retiredTaskConvSet.has(String(entry.id))) {
        entry = null;
        matchType = "none";
        matchedBy = "none";
      }

      // If board progress moved at or after our last supervisor action, clear any accumulated defer streak
      // BEFORE heartbeat-guard or cooldown checks so fresh progress always resets consecutiveDeferCount.
      if (
        caseFile &&
        (caseFile.consecutiveDeferCount || 0) > 0 &&
        rawLastMovedMs > 0 &&
        (!caseFile.lastActionAt || rawLastMovedMs >= Number(caseFile.lastActionAt))
      ) {
        caseFile = { ...caseFile, consecutiveDeferCount: 0 };
        ctx.store.writeTaskCase(proj, sw, task.id, caseFile);
      }

      // Board heartbeat guard: if task moved within the last 120s, worker is actively alive.
      // Exception: if Gemini sidebar explicitly flags an error indicator (entry.is_error) OR shows the chat
      // has already stopped with a blue ready dot (entry.is_ready && !is_in_progress && !is_flagged, e.g. 120-step cap),
      // proceed immediately to grace/inspect instead of stalling for 2 minutes!
      const visiblyStoppedReady = Boolean(entry && entry.is_ready && !entry.is_in_progress && !entry.is_flagged);
      if (!force && !entry?.is_error && !visiblyStoppedReady && lastMovedMs > 0 && nowMs - lastMovedMs < 120_000) {
        ctx.stoppedFirstSeen.delete(trackKey);
        ctx.missingStreaks.delete(trackKey);
        if (caseFile && (caseFile.consecutiveDeferCount || 0) > 0) {
          ctx.store.writeTaskCase(proj, sw, task.id, { ...caseFile, consecutiveDeferCount: 0 });
        }
        continue;
      }

      // Never hijack a conversation ID that is already mapped to a different agent on this board
      if (entry && matchedBy !== "id" && matchedBy !== "live_title_rebind" && isBoundToOtherAgent(ops.conversationIdByAgent, entry.id, task.assignee)) {
        entry = null;
        matchType = offscreenMappedId ? "mapped_id_offscreen" : "none";
        matchedBy = matchType;
      }

      if (matchedBy === "live_title_rebind" && entry?.id) {
        ops.conversationIdByAgent[task.assignee] = entry.id;
        ops.conversationBoundAtByAgent = ops.conversationBoundAtByAgent || {};
        ops.conversationBoundAtByAgent[task.assignee] = Date.now();
        ctx.store.writeBoardOps(proj, sw, ops);
        ctx.store.clearCardsFor({ project: proj, swarm: sw, taskId: task.id });
        ctx.store.appendTimeline({
          kind: "rebind",
          swarm: sw,
          taskId: task.id,
          summary: `发现 ${task.assignee} 实际在活跃会话「${String(entry.title || "").slice(0, 48)}」运行，已自动纠偏绑定 ID`,
        });
      }

      if (entry) {
        ctx.missingStreaks.delete(trackKey);
      }

      if (entry?.is_in_progress || entry?.is_flagged) {
        ctx.stoppedFirstSeen.delete(trackKey);
        if (caseFile && (caseFile.consecutiveDeferCount || 0) > 0) {
          ctx.store.writeTaskCase(proj, sw, task.id, { ...caseFile, consecutiveDeferCount: 0 });
        }
        continue;
      }

      // P1-1: Shorter cooldown (45s) after callback_recover; 30s after idle-deferred handover; otherwise taskCooldownSec (150s)
      const baseCooldownSec = Number(ctx.config.taskCooldownSec || 150);
      const effectiveCooldownSec =
        caseFile?.lastActionKind === "callback_recover"
          ? Math.min(baseCooldownSec, 45)
          : caseFile?.lastActionKind === "handover_deferred_idle"
            ? Math.min(baseCooldownSec, 30)
            : baseCooldownSec;
      if (!force && caseFile?.lastActionAt && nowMs - caseFile.lastActionAt < effectiveCooldownSec * 1000) {
        continue;
      }

      // P0-7: Skip re-inspecting / deep-scrolling a task that ALREADY has an active unresolved escalation card
      // until cardReinspectIntervalSec (600s) elapses OR task state changes (moved/reassigned).
      const activeTaskCard = ctx.store
        .readCards()
        .find((c) => boardKey(c.project, c.swarm) === bKey && c.taskId === task.id);
      if (!force && activeTaskCard) {
        const isMissingPath = !entry;
        const cardKey = String(activeTaskCard.dedupKey || "");
        // Allow missing-path deep-scroll / live-rebind check to clear an old inspect_failed card
        const allowThroughForInspectFailed = isMissingPath && cardKey.startsWith("inspect_failed:");
        if (!allowThroughForInspectFailed) {
          const cardUpdatedMs = parseMs(activeTaskCard.updatedAt || activeTaskCard.createdAt);
          const taskMovedAfterCard = lastMovedMs > 0 && cardUpdatedMs > 0 && lastMovedMs > cardUpdatedMs;
          const assigneeChanged = Boolean(
            activeTaskCard.assignee &&
            String(activeTaskCard.assignee).toLowerCase() !== String(task.assignee || "").toLowerCase(),
          );
          const lastTouchMs = Math.max(cardUpdatedMs, Number(caseFile?.lastActionAt || 0));
          if (!taskMovedAfterCard && !assigneeChanged && lastTouchMs > 0 && nowMs - lastTouchMs < cardReinspectMs) {
            continue;
          }
        }
      }

      // Pre-check local workspace/subprocess activity BEFORE touching Gemini UI (deep sidebar scan or inspectChat):
      // avoids interrupting or switching chats every 3 minutes when a worktree is actively running cargo/codex/tests.
      // CRITICAL FIX for 120-step cap: when the sidebar ALREADY confirms this chat stopped (`!is_in_progress && !is_flagged`),
      // do NOT skip inspection for 15 minutes merely because a file/git mtime was touched 1-5m ago before the 120-step stop!
      // Only defer a visibly stopped chat when a live OS subprocess is still running OR a file was written within 30s.
      if (!force && !entry?.is_error) {
        const chatVisiblyStopped = Boolean(entry && !entry.is_in_progress && !entry.is_flagged);
        const wsWindowMs = chatVisiblyStopped ? 30_000 : WORKSPACE_ACTIVE_WINDOW_MS;
        const wsEarly = hasRecentWorkspaceActivity(proj, state, task, nowMs, {
          windowMs: wsWindowMs,
          listProcessesFn: ctx.listWorktreeProcessesFn,
        });
        if (wsEarly.active) {
          ctx.stoppedFirstSeen.delete(trackKey);
          ctx.missingStreaks.delete(trackKey);
          ctx.store.appendTaskEvent(
            proj,
            sw,
            task,
            "defer_wait",
            `工作区仍有活跃进度 (${wsEarly.sample}${wsEarly.ageMin > 0 ? `, ${wsEarly.ageMin}m 前` : ""})，跳过界面体检与侧边栏扫描`,
            { lastActionAt: nowMs, lastWorkActivityAt: nowMs, lastActionKind: "defer_wait" },
          );
          continue;
        }
      }

      // Pre-fetched inspection snapshot if discovered via fuzzy renamed-blue-dot search
      let preInspected = null;
      let foundViaDeepScroll = false;

      // Case A1: Worker entry not found by exact ID/title -> if NOT mapped_id_offscreen, try fuzzy match against renamed chats!
      const isMappedIdOffscreen = matchType === "mapped_id_offscreen" || Boolean(!entry && offscreenMappedId);
      if (!entry && !isMappedIdOffscreen) {
        const effMoved = lastMovedMs || nowMs;
        if (!force && nowMs - effMoved < Math.min(ctx.config.staleSilenceMinutes, 10) * 60_000) continue;

        const candidates = sidebarMatcher.findRenamedBlueDotCandidates(
          activeSidebarForTask,
          sw,
          ops.conversationIdByAgent,
          4,
          { includeStopped: true, taskId: task.id, projectName: proj ? path.basename(proj) : "" },
        );
        for (const cand of candidates) {
          const candTargetPid = targetPid || cand?._geminiPid || null;
          const candInsp = await ctx.bridge.inspectChat({
            conversationId: cand.id,
            title: cand.title,
            force,
            returnToPrevious: true,
            allowScroll: false,
            targetPid: candTargetPid,
          });
          if (!candInsp?.ok) {
            if (candInsp?.busy) {
              return { acted: uiActionsTaken > 0, uiActionsTaken, wantedForegroundLaunch, earlyReturn: { ok: true, skipped: candInsp.busy } };
            }
            continue;
          }
          if (chatMentionsTaskOrAssignee(candInsp, task, sw)) {
            persistConvMappingIfFree(ctx, proj, sw, ops, task.assignee, cand.id);
            entry = cand;
            matchedBy = "id";
            matchType = "id";
            preInspected = candInsp;
            ctx.store.appendTimeline({
              kind: "bind",
              swarm: sw,
              taskId: task.id,
              summary: `识别到被 Gemini 自动改名的会话「${cand.title}」即 ${task.assignee}，已永久绑定 ID`,
            });
            break;
          }
        }
      }

      // Case A2 (P0-2): Off-screen mappedId OR still missing from sidebar -> debounce >= 3 cycles + full-scroll verify!
      if (!entry) {
        const effMoved = lastMovedMs || nowMs;
        const pastStaleSilence = nowMs - effMoved >= ctx.config.staleSilenceMinutes * 60_000;
        // For unmapped workers, wait staleSilenceMinutes before deep-scrolling; for mapped_id_offscreen, allow deep-scroll once past 120s heartbeat guard!
        if (!force && !isMappedIdOffscreen && !pastStaleSilence) continue;

        // Per-task 5-minute deep-scan cooldown: prevents 45-second infinite deep-scan loops when an off-screen worker
        // is streaming (`is_in_progress=true`) or vanished before `staleSilenceMinutes`.
        const lastDeepAt = ctx.deepScrollCooldowns?.get(trackKey) || 0;
        if (!force && lastDeepAt > 0 && nowMs - lastDeepAt < 300_000) {
          continue;
        }

        const prevMiss = ctx.missingStreaks.get(trackKey) || { count: 0, partialCount: 0, firstAt: nowMs };
        const nextMiss = boardSidebarPartial
          ? { count: prevMiss.count, partialCount: prevMiss.partialCount + 1, firstAt: prevMiss.firstAt }
          : { count: prevMiss.count + 1, partialCount: prevMiss.partialCount, firstAt: prevMiss.firstAt };
        ctx.missingStreaks.set(trackKey, nextMiss);
        // P0-2: Do NOT permanently skip when sidebarPartial=true; require 3 consecutive partial hits OR 3 non-partial misses
        const hitThreshold = boardSidebarPartial ? nextMiss.partialCount >= 3 : nextMiss.count >= 3;
        if (!force && !hitThreshold) continue;

        // Full-scroll sidebar verification (for unbound boards with >1 Gemini app, check ALL instances before assuming missing!)
        let deepVerifiedMissing = true;
        try {
          const scanPids = !boardBridge.bound && allTargetPids.length > 1 ? allTargetPids : [targetPid];
          let deepMatch = { entry: null, matchType: "none", matchedBy: "none", offscreenMappedId: null };
          let deepScanFailed = false;
          for (const scanPid of scanPids) {
            const deepSb = await ctx.bridge.listSidebar({
              allowScroll: true,
              ...(scanPid ? { targetPid: scanPid } : {}),
            });
            if (!deepSb?.ok || !Array.isArray(deepSb.entries)) {
              deepScanFailed = true;
              break;
            }
            let candRaw = sidebarMatcher.matchSidebarForAssignee(deepSb.entries, task.assignee, ops.conversationIdByAgent);
            let candMatch = extractSidebarMatch(candRaw, task.assignee, ops.conversationIdByAgent);
            // If the pinned mappedId does not exist ANYWHERE even after a full-scroll scan, it is stale/dead:
            // retry exact title/mention match without self's dead mappedId (still excluding all other agents' bound IDs!)
            if (!candMatch.entry && candMatch.matchType === "mapped_id_offscreen") {
              const targetLow = String(task.assignee || "").trim().toLowerCase();
              const convWithoutSelf = Object.fromEntries(
                Object.entries(ops.conversationIdByAgent || {}).filter(
                  ([ag]) => String(ag || "").trim().toLowerCase() !== targetLow,
                ),
              );
              const healedRaw = sidebarMatcher.matchSidebarForAssignee(deepSb.entries, task.assignee, convWithoutSelf);
              const healedMatch = extractSidebarMatch(healedRaw, task.assignee, convWithoutSelf);
              if (healedMatch.entry && ["title", "title_mention", "live_title_rebind"].includes(healedMatch.matchedBy)) {
                candMatch = { ...healedMatch, matchedBy: "live_title_rebind" };
              }
            }
            if (candMatch.entry) {
              deepMatch = {
                ...candMatch,
                entry: scanPid && candMatch.entry._geminiPid == null
                  ? { ...candMatch.entry, _geminiPid: scanPid }
                  : candMatch.entry,
              };
              break;
            }
          }
          if (deepScanFailed) {
            // Fail-closed: never emit false missing-worker alarms when deep sidebar verification fails/times out
            continue;
          }
          if (deepMatch.entry) {
            deepVerifiedMissing = false;
            ctx.missingStreaks.delete(trackKey);
            ctx.deepScrollCooldowns?.set(trackKey, nowMs);
            entry = deepMatch.entry;
            matchedBy = deepMatch.matchedBy;
            matchType = deepMatch.matchType;
            // P0-2: Immediately persist found entry.id (if not bound to another agent)
            if (entry.id) {
              if (matchedBy === "live_title_rebind") {
                ops.conversationIdByAgent[task.assignee] = entry.id;
                ctx.store.writeBoardOps(proj, sw, ops);
              } else {
                persistConvMappingIfFree(ctx, proj, sw, ops, task.assignee, entry.id);
              }
            }
            if (entry.is_in_progress || entry.is_flagged) {
              ctx.stoppedFirstSeen.delete(trackKey);
              ctx.store.clearCardsFor({ project: proj, swarm: sw, taskId: task.id });
              continue;
            }
            // P0-2 CRITICAL: Worker found off-screen and STOPPED -> DO NOT `continue`!
            // Fall through right in this cycle to inspect & handle it (with allowScroll: true).
            foundViaDeepScroll = true;
            const seededFirst = Math.min(prevMiss.firstAt, nowMs - ctx.config.stoppedGraceSec * 1000);
            ctx.stoppedFirstSeen.set(trackKey, seededFirst);
          }
        } catch {
          continue;
        }

        if (deepVerifiedMissing) {
          // If mapped_id_offscreen vanished before staleSilenceMinutes, reset streak & apply 5m cooldown instead of re-scrolling every 45s!
          if (!force && !pastStaleSilence) {
            ctx.missingStreaks.delete(trackKey);
            ctx.deepScrollCooldowns?.set(trackKey, nowMs);
            continue;
          }

          // P0-2 & P0-6: Do NOT let !boardHasStreamingChat block parallel-wave handover when a dead worker truly vanished,
          // EXCEPT refuse to steal a task whose worktree/locked files were modified on disk within 15 min or have a live subprocess!
          const wsMissing = !force
            ? hasRecentWorkspaceActivity(proj, state, task, nowMs, { listProcessesFn: ctx.listWorktreeProcessesFn })
            : { active: false };
          if (wsMissing.active) {
            ctx.store.appendTaskEvent(
              proj,
              sw,
              task,
              "defer_wait",
              `工作区仍有活跃进度 (${wsMissing.sample}${wsMissing.ageMin > 0 ? `, ${wsMissing.ageMin}m 前` : ""})，暂缓失联换窗`,
              { lastActionAt: nowMs, lastWorkActivityAt: nowMs, lastActionKind: "defer_wait" },
            );
            continue;
          }
          if ((caseFile?.handoverCount || 0) < 1 && hasHandoverSlot) {
            if (!canLaunchForeground) {
              wantedForegroundLaunch = true;
            } else {
              const ho = await ctx._launchHandoverWorker({
                project: proj,
                swarm: sw,
                taskId: task.id,
                handoffBrief: `原执行窗口 ${task.assignee} 已失联静默超过 ${Math.round((nowMs - effMoved) / 60_000)} 分钟，Supervisor 已自动释放旧锁并将 #${task.id}（${task.title}）预留给你接力。请认领 #${task.id}，先检查工作区现有进度与测试状态，补齐剩余部分并提交 swarmctl done。`,
                reason: `原窗 ${task.assignee} 失联超时，自动释放旧锁并换新窗接管`,
                sidebarEntries,
                canLaunchForeground,
              });
              if (ho.ok) {
                ctx.store.appendTaskEvent(proj, sw, task, "auto_handover_missing", `失联自动释放并新窗接管: ${ho.workerName}`, {
                  handoverCount: (caseFile?.handoverCount || 0) + 1,
                  consecutiveDeferCount: 0,
                  lastActionAt: Date.now(),
                  lastActionKind: "handover",
                });
                uiActionsTaken++;
                continue;
              }
            }
          }

          const { card, isNew } = ctx.store.upsertCard({
            dedupKey: `missing:${trackKey}`,
            severity: "warn",
            swarm: sw,
            project: proj,
            taskId: task.id,
            assignee: task.assignee,
            title: `${task.assignee} 失联超过 ${Math.round((nowMs - effMoved) / 60_000)}m`,
            summary: `看板显示 #${task.id}（${task.title}）仍为 in_progress，但侧边栏未找到该会话。`,
            recommendation: "建议点击下方按钮自动释放旧锁并开干净新窗接管。",
            actions: [
              { id: "handover_new_window", label: "🚀 释放并开新窗接管" },
              { id: "dismiss", label: "忽略" },
            ],
          });
          // P0-2: Always record lastActionAt (even if card already existed) so we never deep-scroll storm every 15s!
          if (isNew) {
            ctx.store.appendTaskEvent(proj, sw, task, "missing_sidebar", "侧边栏未找到对应会话，已生成人工批示卡", {
              escalatedCardId: card.id,
              lastActionAt: Date.now(),
              lastActionKind: "missing_sidebar",
            });
            ctx.notifyFn(`AI Supervisor · ${sw} Worker 失联`, `${task.assignee} (#${task.id}) 在侧边栏未找到且超时静默。`);
          } else {
            ctx.store.writeTaskCase(proj, sw, task.id, {
              ...(caseFile || { taskId: task.id, swarm: sw, project: proj, title: task.title, assignee: task.assignee, status: task.status }),
              escalatedCardId: card.id,
              lastActionAt: Date.now(),
              lastActionKind: "missing_sidebar",
            });
          }
          continue;
        }
      }

      // Grace period so we don't interrupt normal turn transitions
      // P0-1: Do NOT silently skip stopped title/mention matches merely because boardHasStreamingChat === true;
      // inspect once is_ready OR stopped beyond stoppedGraceSec, then verify & persist entry.id!
      const firstStopped = ctx.stoppedFirstSeen.get(trackKey) || nowMs;
      ctx.stoppedFirstSeen.set(trackKey, firstStopped);
      if (!preInspected && !foundViaDeepScroll && !force && !entry.is_ready && nowMs - firstStopped < ctx.config.stoppedGraceSec * 1000) {
        continue;
      }

      // Inspect live chat via frozen AX Bridge (reuse preInspected if already inspected during fuzzy discovery)
      const entryTargetPid = targetPid || entry?._geminiPid || null;
      const insp = preInspected || (await ctx.bridge.inspectChat({
        conversationId: entry.id,
        title: entry.title,
        force,
        returnToPrevious: true,
        allowScroll: foundViaDeepScroll,
        targetPid: entryTargetPid,
      }));
      if (!insp?.ok) {
        if (insp?.busy) {
          return { acted: uiActionsTaken > 0, uiActionsTaken, wantedForegroundLaunch, earlyReturn: { ok: true, skipped: insp.busy } };
        }
        const errCode = String(insp?.error || "inspect_failed");
        const nextFails = (caseFile?.inspectFailCount || 0) + 1;
        const effMoved = lastMovedMs || nowMs;
        const silentMinutes = Math.round((nowMs - effMoved) / 60_000);
        const curCase = ctx.store.appendTaskEvent(
          proj,
          sw,
          task,
          "inspect_failed",
          `读取会话失败 (${errCode}, 第 ${nextFails} 次)`,
          {
            inspectFailCount: nextFails,
            lastActionAt: nowMs,
            lastActionKind: "inspect_failed",
          },
        );
        ctx.store.appendTimeline({
          kind: "inspect_failed",
          swarm: sw,
          taskId: task.id,
          summary: `检查 ${task.assignee} (#${task.id}) 失败 (${errCode}，第 ${nextFails} 次)`,
        });

        const wsInspect = !force
          ? hasRecentWorkspaceActivity(proj, state, task, nowMs, { listProcessesFn: ctx.listWorktreeProcessesFn })
          : { active: false };
        const pastInspectSilence = force || silentMinutes >= ctx.config.staleSilenceMinutes;
        const requiredFails = errCode === "window_title_mismatch" ? 3 : 2;
        const wantsAutoHandover =
          !wsInspect.active &&
          pastInspectSilence &&
          (nextFails >= requiredFails || errCode === "scan_queue_timeout") &&
          (curCase.handoverCount || 0) < 1 &&
          hasHandoverSlot;

        if (wantsAutoHandover && !canLaunchForeground) {
          wantedForegroundLaunch = true;
        }

        if (wantsAutoHandover && canLaunchForeground) {
          const ho = await ctx._launchHandoverWorker({
            project: proj,
            swarm: sw,
            taskId: task.id,
            handoffBrief: `原执行窗口 ${task.assignee} 已停流（静默约 ${silentMinutes} 分钟）且长对话树导致自动体检超时 (${errCode})，Supervisor 已自动释放旧锁并将 #${task.id}（${task.title}）预留给你接力。请认领 #${task.id}，先检查工作区已有代码改动与测试状态，补齐剩余收尾并提交 swarmctl done。`,
            reason: `原窗 ${task.assignee} 停流且体检超时 (${errCode})，自动释放旧锁并换干净新窗接管`,
            sidebarEntries,
            canLaunchForeground,
          });
          if (ho.ok) {
            ctx.store.appendTaskEvent(proj, sw, task, "auto_handover_inspect_timeout", `体检超时自动换新窗接管: ${ho.workerName}`, {
              handoverCount: (curCase.handoverCount || 0) + 1,
              inspectFailCount: 0,
              consecutiveDeferCount: 0,
              lastActionAt: Date.now(),
              lastActionKind: "handover",
            });
            uiActionsTaken++;
            continue;
          }
        }

        if (nextFails >= 2) {
          const { isNew } = ctx.store.upsertCard({
            dedupKey: `inspect_failed:${trackKey}`,
            severity: "warn",
            swarm: sw,
            project: proj,
            taskId: task.id,
            assignee: task.assignee,
            conversationId: entry.id,
            title: `${task.assignee} (#${task.id}) 会话体检连续超时`,
            summary: `连续 ${nextFails} 次读取「${entry.title}」失败（${errCode}，任务已静默 ${silentMinutes} 分钟），通常因单会话消息树过长导致。`,
            recommendation: "建议点击下方按钮释放旧锁并开启干净新窗接管。",
            actions: [
              { id: "handover_new_window", label: "🚀 释放并开新窗接管" },
              { id: "reply_continue", label: "▶ 直接发「继续」" },
              { id: "dismiss", label: "忽略" },
            ],
          });
          if (isNew) {
            ctx.notifyFn(`AI Supervisor · ${sw} 会话体检超时`, `${task.assignee} (#${task.id}) 读取失败 (${errCode})，建议换新窗接管。`);
          }
        }
        // Non-UI failure / escalation card must NOT starve downstream tasks (P0-7)
        continue;
      }

      if (insp.is_streaming) {
        ctx.stoppedFirstSeen.delete(trackKey);
        ctx.store.clearCardsFor({ project: proj, swarm: sw, taskId: task.id });
        if (caseFile && (caseFile.consecutiveDeferCount || 0) > 0) {
          ctx.store.writeTaskCase(proj, sw, task.id, { ...caseFile, consecutiveDeferCount: 0 });
        }
        continue;
      }

      // P0-1: Verify weak prefix matches and persist verified idle title/mention matches into ops.conversationIdByAgent
      if (entry.id && matchedBy !== "id") {
        const verifiedByTitle = matchedBy === "title" || matchedBy === "title_mention";
        const verifiedByContent = chatMentionsTaskOrAssignee(insp, task, sw);
        if (verifiedByTitle || verifiedByContent) {
          persistConvMappingIfFree(ctx, proj, sw, ops, task.assignee, entry.id);
        } else if (matchedBy === "prefix" && boardHasStreamingChat && !force) {
          // Unverified weak prefix match while another chat on this board is streaming -> do not misdiagnose unrelated chat
          continue;
        }
      }

      // Successful inspection supersedes any previous inspect_failed timeout escalation card for this task
      const existingCards = ctx.store.readCards();
      const prunedInspect = existingCards.filter(
        (c) => !(String(c.dedupKey || "").startsWith("inspect_failed:") && boardKey(c.project, c.swarm) === bKey && c.taskId === task.id),
      );
      if (prunedInspect.length !== existingCards.length) {
        ctx.store.writeCards(prunedInspect);
      }

      // P0-5: Log exact has_composer & composer_draft_empty booleans in chronicle (not only flattened composer_ready)
      const hasComposer = Boolean(insp.has_composer ?? true);
      const composerDraftEmpty = Boolean(insp.composer_draft_empty ?? true);
      const composerReadyNow = hasComposer && composerDraftEmpty;
      // Reset consecutiveDeferCount if task progressed since last Supervisor action
      const progressedSinceLastAction = lastMovedMs > 0 && Number(caseFile?.lastActionAt || 0) > 0 && lastMovedMs > Number(caseFile.lastActionAt);
      const baseConsecutiveDefers = progressedSinceLastAction ? 0 : Number(caseFile?.consecutiveDeferCount || 0);

      const updatedCase = ctx.store.appendTaskEvent(
        proj,
        sw,
        task,
        "inspected",
        `composer_ready=${composerReadyNow}, has_composer=${hasComposer}, composer_draft_empty=${composerDraftEmpty}, streaming=false, unread_dot=${Boolean(entry.is_ready)}, banner=${insp.error_banner || "none"}`,
        {
          inspectFailCount: 0,
          consecutiveDeferCount: baseConsecutiveDefers,
          lastChatSummary: String(insp.last_assistant_reply || "").slice(-600),
          lastErrorBanner: String(insp.error_banner || "").slice(0, 140),
        },
      );

      const hard = taskDiagnostics.hardPreFilterChat({
        lastAssistantReply: insp.last_assistant_reply,
        errorBanner: insp.error_banner,
        hardFilter: insp.hard_filter,
      });

      if (hard?.kind === "poisoned_session" || poisonedSet.has(entry.id.toLowerCase()) || poisonedSet.has(entry.title.toLowerCase())) {
        ops.poisonedConversations = [...(ops.poisonedConversations || []), entry.id, entry.title];
        ctx.store.writeBoardOps(proj, sw, ops);
        const curCase = ctx.store.appendTaskEvent(proj, sw, task, "poisoned", hard?.reason || "会话已拉黑", {
          poisonedConversations: [...(updatedCase.poisonedConversations || []), entry.id],
          lastActionAt: nowMs,
          lastActionKind: "poisoned",
        });
        const richHandoffBrief = taskDiagnostics.buildHandoverFocusBrief({
          task,
          lastAssistantReply: insp.last_assistant_reply,
          reason: hard?.reason || "原会话触发单会话工具安全策略误判拦截 (POLICY_DECISION_DENY)",
        });
        const previewNextName = boardPolicy.nextFreshWorkerName(state, {
          role: "worker",
          swarm: sw,
          reservedNames: [...readRecentReservations(proj, sw), ...(ops.spawnedNames || [])],
          sidebarEntries: boardSidebarEntries,
          ops,
        });
        const copyPrompt = buildWorkerLaunchPrompt({
          name: previewNextName,
          role: "worker",
          project: proj,
          swarm: sw,
          focus: richHandoffBrief,
          mode: "cli",
          requireReview: isReviewRequired(state),
          isolationMode: isolationPolicy(state).mode,
          taskId: task.id,
          taskTitle: task.title || null,
        });
        // P1-4 + P0-6: poisoned_session handover MUST check canLaunchForeground and use 1-for-1 effectiveGlobalAfterRelease!
        // Allow up to 2 automatic fresh-window handovers per task (e.g. coding + Round 2 review) before escalating to human.
        if ((curCase.handoverCount || 0) < 2) {
          if (hasHandoverSlot) {
            if (!canLaunchForeground) {
              wantedForegroundLaunch = true;
              ctx.store.appendTaskEvent(proj, sw, task, "handover_deferred", "原会话触发工具策略拦截，等待用户空闲后自动换新窗接管", {
                lastActionAt: nowMs,
                lastActionKind: "handover_deferred_idle",
              });
            } else {
              const ho = await ctx._launchHandoverWorker({
                project: proj,
                swarm: sw,
                taskId: task.id,
                handoffBrief: richHandoffBrief,
                reason: "原会话触发工具安全策略误判拦截 (POLICY_DECISION_DENY)，携带提取交接摘要换干净新窗接管",
                sidebarEntries,
                canLaunchForeground,
              });
              if (ho.ok) {
                ctx.store.writeTaskCase(proj, sw, task.id, {
                  ...curCase,
                  handoverCount: (curCase.handoverCount || 0) + 1,
                  consecutiveDeferCount: 0,
                  lastActionAt: Date.now(),
                  lastActionKind: "handover",
                });
                uiActionsTaken++;
              }
            }
          } else {
            // First-time POLICY_DECISION_DENY while global slots exceed cap: release poisoned task & locks to clean `todo`
            // with full handover context so wave_relay auto-spawns a fresh window as soon as a slot frees (or human 1-click launches/copies).
            const rel = await ctx._releaseTaskForHandover(
              store,
              task.id,
              "原会话触发单会话工具安全策略误判拦截 (POLICY_DECISION_DENY)，并发槽位已满，已自动释放锁并保存交接摘要等待空闲槽位接力",
              { reserveFor: null, handoffSummary: richHandoffBrief },
            );
            if (rel.released) {
              task.status = "todo";
              task.assignee = null;
              task.handover = {
                from: curCase.assignee || task.assignee || "previous-worker",
                at: new Date().toISOString(),
                summary: richHandoffBrief,
                worktreePath: task.worktree?.path || null,
                commitSha: rel.worktreeCheckpoint?.commitSha || task.worktree?.lastCheckpointSha || null,
              };
            }
            ctx.store.upsertCard({
              dedupKey: `handover_queued:${bKey}#${task.id}`,
              severity: "warn",
              swarm: sw,
              project: proj,
              taskId: task.id,
              assignee: "",
              conversationId: entry.id,
              title: `#${task.id} 触发策略拦截，已释放锁待新窗接力`,
              summary: `原会话 ${curCase.assignee || "worker"} 命中 POLICY_DECISION_DENY（当前并发槽位已满 ${globalActive}/${ctx.config.maxGlobalWorkers}），已自动释放旧锁并提取交接上下文，槽位空闲后将自动开干净新窗接力。`,
              recommendation: "等待空闲槽位自动接力，或直接点下方按钮立即插队开新窗 / 一键复制完整接力提示词。",
              handoffBrief: richHandoffBrief,
              copyPrompt,
              actions: [
                { id: "handover_new_window", label: "🚀 立即开干净新窗接力" },
                { id: "copy_prompt", label: "📋 复制交接提示词" },
                { id: "dismiss", label: "忽略" },
              ],
            });
            ctx.store.appendTimeline({
              kind: "handover_queued",
              swarm: sw,
              taskId: task.id,
              summary: `原窗命中 POLICY_DECISION_DENY，已自动释放 #${task.id} 锁并保存交接摘要（待空闲槽位自动开新窗）`,
            });
          }
        } else {
          ctx.store.upsertCard({
            dedupKey: `poisoned:${trackKey}`,
            severity: "error",
            swarm: sw,
            project: proj,
            taskId: task.id,
            assignee: task.assignee,
            conversationId: entry.id,
            title: `${task.assignee} 再次触发工具策略拦截，需人工核查`,
            summary: hard?.reason || "同一任务在新会话再次触发 POLICY_DECISION_DENY，已停止自动换窗。",
            recommendation: "请检查任务提示词或目标文件是否含易误触防注入分类器的指令文本，确认后可一键换新窗或复制交接提示词。",
            handoffBrief: richHandoffBrief,
            copyPrompt,
            actions: [
              { id: "handover_new_window", label: "🚀 手动换新窗接管" },
              { id: "copy_prompt", label: "📋 复制交接提示词" },
              { id: "dismiss", label: "忽略" },
            ],
          });
        }
        continue;
      }

      if (hard) {
        const { isNew } = ctx.store.upsertCard({
          dedupKey: `hard:${trackKey}:${hard.kind}`,
          severity: "error",
          swarm: sw,
          project: proj,
          taskId: task.id,
          assignee: task.assignee,
          conversationId: entry.id,
          title: `${task.assignee} · ${hard.kind === "quota_limit" ? "触发额度上限" : "需要人工授权"}`,
          summary: hard.reason,
          recommendation: "请检查 Gemini App 提示后再恢复。",
          actions: [{ id: "dismiss", label: "知道了" }],
        });
        ctx.store.writeTaskCase(proj, sw, task.id, { ...updatedCase, lastActionAt: nowMs, lastActionKind: "hard_stop" });
        if (isNew) ctx.notifyFn(`AI Supervisor · ${sw} 需要人工处理`, `${task.assignee}: ${hard.reason}`);
        // Non-UI escalation card must NOT block downstream tasks (P0-7)
        continue;
      }

      const isCallbackDropRecovery =
        taskDiagnostics.isSubagentCallbackChannelDrop(`${insp.last_assistant_reply || ""}\n${insp.error_banner || ""}`) &&
        (updatedCase.callbackRecoveryCount || 0) < MAX_CALLBACK_RECOVERIES_PER_TASK;

      // Check resume cap before calling AI: hand over 1-for-1 to a fresh window when possible
      if (!isCallbackDropRecovery && (updatedCase.resumeCount || 0) >= ctx.config.maxResumesPerTask) {
        if (hasHandoverSlot && (updatedCase.handoverCount || 0) < 1) {
          if (!canLaunchForeground) {
            wantedForegroundLaunch = true;
          } else {
            const ho = await ctx._launchHandoverWorker({
              project: proj,
              swarm: sw,
              taskId: task.id,
              handoffBrief: `原窗口 ${task.assignee} 已续跑 ${updatedCase.resumeCount} 次仍未结单。请认领 #${task.id}（${task.title}），先核验工作区现有改动与测试；已完成则跑最小验证后 swarmctl done，否则补齐剩余部分。`,
              reason: `续跑达上限 ${updatedCase.resumeCount} 次，自动释放并换新窗接管`,
              sidebarEntries,
              canLaunchForeground,
            });
            if (ho.ok) {
              ctx.store.appendTaskEvent(proj, sw, task, "handover", `续跑达上限自动换窗: ${ho.workerName}`, {
                handoverCount: (updatedCase.handoverCount || 0) + 1,
                consecutiveDeferCount: 0,
                lastActionAt: Date.now(),
                lastActionKind: "handover",
              });
              ctx.stoppedFirstSeen.delete(trackKey);
              uiActionsTaken++;
              continue;
            }
          }
        }
        const { isNew } = ctx.store.upsertCard({
          dedupKey: `cap:${trackKey}`,
          severity: "warn",
          swarm: sw,
          project: proj,
          taskId: task.id,
          assignee: task.assignee,
          conversationId: entry.id,
          title: `${task.assignee} 已续跑 ${updatedCase.resumeCount} 次仍未完成`,
          summary: `任务 #${task.id}（${task.title}）已达自动续跑上限，防死循环已暂停自动操作。`,
          recommendation: "建议换干净新窗口接管，或人工排查阻塞点。",
          actions: [
            { id: "handover_new_window", label: "🚀 换新窗接管" },
            { id: "reply_continue", label: "▶ 再发一次继续" },
            { id: "dismiss", label: "忽略" },
          ],
        });
        ctx.store.writeTaskCase(proj, sw, task.id, { ...updatedCase, lastActionAt: nowMs, lastActionKind: "resume_cap" });
        if (isNew) ctx.notifyFn(`AI Supervisor · ${sw} 续跑达上限`, `${task.assignee} (#${task.id}) 已续跑 ${updatedCase.resumeCount} 次，等待确认。`);
        continue;
      }

      // Ask external AI Supervisor (with deterministic fallback + cross-board same-project lock context)
      const verdict = await ctx.decideInterruptedTask({ state, task, chatSnap: insp, caseFile: updatedCase, loadedBoards });
      const actionDoneAt = Date.now();

      if (verdict.action === "reply_current") {
        // P1-1: Use smart non-misleading callback continuation text when recovering callback drops
        const replyText =
          verdict.preserveResumeBudget && typeof taskDiagnostics.buildCallbackRecoveryReply === "function"
            ? taskDiagnostics.buildCallbackRecoveryReply(task.id, insp.last_assistant_reply)
            : verdict.reply || "继续";
        const sent = await ctx.bridge.sendReply({
          conversationId: entry.id,
          title: entry.title,
          text: replyText,
          force,
          returnToPrevious: true,
          targetPid: entryTargetPid,
        });
        if (sent?.ok) {
          ctx.store.clearCardsFor({ project: proj, swarm: sw, taskId: task.id });
          const countPatch = verdict.preserveResumeBudget
            ? { callbackRecoveryCount: (updatedCase.callbackRecoveryCount || 0) + 1, lastActionKind: "callback_recover" }
            : { resumeCount: (updatedCase.resumeCount || 0) + 1, lastActionKind: "resume" };
          ctx.store.appendTaskEvent(proj, sw, task, "reply_current", `[${verdict.source}] ${verdict.reason}`, {
            ...countPatch,
            consecutiveDeferCount: 0,
            lastActionAt: Date.now(),
          });
          ctx.store.appendTimeline({
            kind: verdict.preserveResumeBudget ? "callback_recover" : "resume",
            swarm: sw,
            taskId: task.id,
            summary: `[${verdict.source}] ${verdict.preserveResumeBudget ? "恢复通道" : "续跑"} ${task.assignee} (#${task.id}): ${verdict.reason}`,
          });
          ctx.stoppedFirstSeen.delete(trackKey);
          uiActionsTaken++;
        } else {
          ctx.store.appendTaskEvent(proj, sw, task, "reply_failed", `发送失败: ${sent?.error || sent?.note || "unknown"}`, {
            lastActionAt: Date.now(),
            lastActionKind: "reply_failed",
          });
        }
      } else if (verdict.action === "handover_new_window") {
        if (hasHandoverSlot && (updatedCase.handoverCount || 0) < 2) {
          if (!canLaunchForeground) {
            wantedForegroundLaunch = true;
            ctx.store.appendTaskEvent(proj, sw, task, "handover_deferred", "等待用户空闲后自动换窗接管", {
              lastActionAt: actionDoneAt,
              lastActionKind: "handover_deferred_idle",
            });
          } else {
            const ho = await ctx._launchHandoverWorker({
              project: proj,
              swarm: sw,
              taskId: task.id,
              handoffBrief: verdict.handoff_brief || `请接管 #${task.id}（${task.title}）并完成剩余验证后提交 swarmctl done。`,
              reason: verdict.reason,
              sidebarEntries,
              canLaunchForeground,
            });
            if (ho.ok) {
              ctx.store.appendTaskEvent(proj, sw, task, "handover", `[${verdict.source}] 新窗 ${ho.workerName}: ${verdict.reason}`, {
                handoverCount: (updatedCase.handoverCount || 0) + 1,
                consecutiveDeferCount: 0,
                lastActionAt: Date.now(),
                lastActionKind: "handover",
              });
              uiActionsTaken++;
            } else {
              ctx.store.appendTaskEvent(proj, sw, task, "handover_failed", `开窗失败: ${ho.code || ho.error || "unknown"}`, {
                lastActionAt: Date.now(),
                lastActionKind: "handover_failed",
              });
            }
          }
        } else {
          ctx.store.appendTaskEvent(proj, sw, task, "handover_deferred", "达到全局并发或换窗上限，暂缓", {
            lastActionAt: actionDoneAt,
            lastActionKind: "handover_deferred",
          });
        }
      } else if (verdict.action === "defer_wait") {
        // P0-5: Track consecutiveDeferCount; escalate clear human card once reaching MAX_CONSECUTIVE_DEFERS_PER_TASK (3)
        // P0-7: defer_wait is NOT a UI action -> NEVER increment uiActionsTaken!
        const nextDeferCount = (updatedCase.consecutiveDeferCount || 0) + 1;
        if (nextDeferCount >= MAX_CONSECUTIVE_DEFERS_PER_TASK) {
          const { card, isNew } = ctx.store.upsertCard({
            dedupKey: `defer_cap:${trackKey}`,
            severity: "warn",
            swarm: sw,
            project: proj,
            taskId: task.id,
            assignee: task.assignee,
            conversationId: entry.id,
            title: `${task.assignee} (#${task.id}) 连续 ${nextDeferCount} 次暂缓仍未恢复`,
            summary: `已连续 ${nextDeferCount} 轮暂缓观察（has_composer=${hasComposer}, composer_draft_empty=${composerDraftEmpty}，原因：${verdict.reason}），停止空转等待。`,
            recommendation: "请检查 Gemini 输入框是否残留草稿或确认弹窗，确认后可一键续跑或换新窗接管。",
            actions: [
              { id: "reply_continue", label: "▶ 发「继续」" },
              { id: "handover_new_window", label: "🚀 换新窗接管" },
              { id: "dismiss", label: "忽略" },
            ],
          });
          ctx.store.appendTaskEvent(proj, sw, task, "defer_cap_escalated", `连续暂缓达 ${nextDeferCount} 次上限，升级人工批示: ${verdict.reason}`, {
            consecutiveDeferCount: nextDeferCount,
            escalatedCardId: card.id,
            lastActionAt: actionDoneAt,
            lastActionKind: "defer_cap_escalated",
          });
          if (isNew) {
            ctx.store.appendTimeline({
              kind: "escalate",
              swarm: sw,
              taskId: task.id,
              summary: `${task.assignee} (#${task.id}) 连续 ${nextDeferCount} 次暂缓仍未恢复，已升级人工批示卡`,
            });
            ctx.notifyFn(`AI Supervisor · ${sw} 连续暂缓待核查`, card.title);
          }
        } else {
          ctx.store.appendTaskEvent(proj, sw, task, "defer_wait", `[${verdict.source}] ${verdict.reason} (${nextDeferCount}/${MAX_CONSECUTIVE_DEFERS_PER_TASK})`, {
            consecutiveDeferCount: nextDeferCount,
            lastActionAt: actionDoneAt,
            lastActionKind: "defer_wait",
          });
          ctx.store.appendTimeline({
            kind: "defer",
            swarm: sw,
            taskId: task.id,
            summary: `[${verdict.source}] 暂缓观察 ${task.assignee} (#${task.id}) (${nextDeferCount}/${MAX_CONSECUTIVE_DEFERS_PER_TASK}): ${verdict.reason}`,
          });
        }
      } else if (verdict.action === "mark_done_and_clear") {
        // P1-10: Monotonically track totalNudges and enforce maxNudgesPerTask (default 2) so Supervisor never spams 4+ nudges
        // when a worker is waiting on a host background job and ticks updatedAt/lastSeen.
        const totalNudges = Number(updatedCase.nudgeCount || 0);
        const lastNudgeAt = Number(updatedCase.lastNudgeAt || 0);
        const movedSinceNudge = lastNudgeAt > 0 && rawLastMovedMs > lastNudgeAt;
        const nudgesSinceMove = movedSinceNudge ? 0 : totalNudges;
        const isFinalReport = taskDiagnostics.looksLikeFinalReport(insp.last_assistant_reply || "");
        const effMoved = lastMovedMs || nowMs;
        const claimedAtMs = parseMs(task?.claimedAt);
        const minNudgeGraceMs = Math.max(5 * 60_000, Math.round((ctx.config.staleSilenceMinutes || 10) * 60_000 * 0.5));
        const pastStaleSilence = force || nowMs - effMoved >= ctx.config.staleSilenceMinutes * 60_000;
        // Chat is already confirmed non-streaming & stopped by inspectChat above: only defer when a live OS
        // subprocess is active OR a file was written within 30s (never blind-defer 15m on pre-stop file edits!).
        const wsActivity = !force
          ? hasRecentWorkspaceActivity(proj, state, task, nowMs, {
              windowMs: 30_000,
              listProcessesFn: ctx.listWorktreeProcessesFn,
            })
          : { active: false };

        if (!force && !isFinalReport && claimedAtMs > 0 && nowMs - claimedAtMs < minNudgeGraceMs) {
          ctx.store.appendTaskEvent(
            proj,
            sw,
            task,
            "defer_wait",
            `任务刚于 ${Math.max(1, Math.round((nowMs - claimedAtMs) / 60_000))}m 前认领，处于启动保护期，暂缓催单防误打断`,
            { lastActionAt: actionDoneAt, lastActionKind: "defer_wait" },
          );
          continue;
        }

        if (wsActivity.active) {
          ctx.store.appendTaskEvent(
            proj,
            sw,
            task,
            "defer_wait",
            `工作区仍有活跃进度 (${wsActivity.sample}${wsActivity.ageMin > 0 ? `, ${wsActivity.ageMin}m 前` : ""})，原窗口/后台任务仍在执行，暂缓催单与换窗`,
            { lastActionAt: actionDoneAt, lastWorkActivityAt: nowMs, lastActionKind: "defer_wait" },
          );
          ctx.store.appendTimeline({
            kind: "defer",
            swarm: sw,
            taskId: task.id,
            summary: `检测到 ${task.assignee} (#${task.id}) 工作区仍活跃 (${wsActivity.sample})，已防误抢暂缓换窗`,
          });
          continue;
        }

        const shouldNudge =
          totalNudges < maxNudgesPerTask &&
          (nudgesSinceMove < 1 || (!isFinalReport && !pastStaleSilence));
        const readyForAutoHandover =
          isFinalReport || (pastStaleSilence && totalNudges >= maxNudgesPerTask) || force;

        if (shouldNudge) {
          const nudgeText = taskDiagnostics.buildDoneOrContinueNudge(task.id);
          const nudged = await ctx.bridge.sendReply({
            conversationId: entry.id,
            title: entry.title,
            text: nudgeText,
            force,
            returnToPrevious: true,
            targetPid: entryTargetPid,
          });
          const nextNudgeCount = totalNudges + 1;
          if (nudged?.ok) {
            ctx.store.appendTaskEvent(proj, sw, task, "nudge_done", `催单补提交 swarmctl done (${nextNudgeCount}/${maxNudgesPerTask}): ${verdict.reason}`, {
              nudgeCount: nextNudgeCount,
              consecutiveDeferCount: 0,
              lastNudgeAt: Date.now(),
              lastActionAt: Date.now(),
              lastActionKind: "nudge_done",
            });
            ctx.store.clearCardsFor({ project: proj, swarm: sw, taskId: task.id });
            ctx.stoppedFirstSeen.delete(trackKey);
            ctx.store.appendTimeline({
              kind: "nudge",
              swarm: sw,
              taskId: task.id,
              summary: `对话已休眠但看板未结单，已向 ${task.assignee} (#${task.id}) 发送补跑 swarmctl done 催单 (${nextNudgeCount}/${maxNudgesPerTask})`,
            });
            uiActionsTaken++;
          } else {
            const { card, isNew } = ctx.store.upsertCard({
              dedupKey: `zombie:${trackKey}`,
              severity: "warn",
              swarm: sw,
              project: proj,
              taskId: task.id,
              assignee: task.assignee,
              conversationId: entry.id,
              title: `${task.assignee} (#${task.id}) 对话已休眠但看板未结单`,
              summary: `对话已停止且自动催单失败 (${nudged?.error || nudged?.note || "send_failed"})，任务仍卡在 in_progress。`,
              recommendation: "点击「释放任务并开新窗核验」将自动退回 todo、解锁文件并拉起新窗收口。",
              actions: [
                { id: "handover_new_window", label: "🚀 释放并开新窗核验" },
                { id: "dismiss", label: "忽略" },
              ],
            });
            ctx.store.appendTaskEvent(proj, sw, task, "zombie_escalated", verdict.reason, {
              nudgeCount: nextNudgeCount,
              escalatedCardId: card.id,
              lastActionAt: Date.now(),
              lastActionKind: "zombie_escalated",
            });
            if (isNew) ctx.notifyFn(`AI Supervisor · ${sw} 未结单提醒`, card.title);
          }
        } else if (readyForAutoHandover) {
          if (hasHandoverSlot && (updatedCase.handoverCount || 0) < 1) {
            if (!canLaunchForeground) {
              wantedForegroundLaunch = true;
            } else {
              const ho = await ctx._launchHandoverWorker({
                project: proj,
                swarm: sw,
                taskId: task.id,
                handoffBrief: `原窗口 ${task.assignee} 已停止且催单后仍未提交 swarmctl done。请认领 #${task.id}（${task.title}），核验工作区现有改动与测试；已完成则跑最小验证后直接 swarmctl done，否则补齐剩余部分。`,
                reason: "催单后仍未结单，自动释放并开新窗核验收口",
                sidebarEntries,
                canLaunchForeground,
              });
              if (ho.ok) {
                ctx.store.appendTaskEvent(proj, sw, task, "handover", `催单无果自动换窗核验: ${ho.workerName}`, {
                  handoverCount: (updatedCase.handoverCount || 0) + 1,
                  consecutiveDeferCount: 0,
                  lastActionAt: Date.now(),
                  lastActionKind: "handover",
                });
                ctx.stoppedFirstSeen.delete(trackKey);
                uiActionsTaken++;
                continue;
              }
            }
          }
          const { card, isNew } = ctx.store.upsertCard({
            dedupKey: `zombie:${trackKey}`,
            severity: "warn",
            swarm: sw,
            project: proj,
            taskId: task.id,
            assignee: task.assignee,
            conversationId: entry.id,
            title: `${task.assignee} (#${task.id}) 催单后仍未提交 swarmctl done`,
            summary: `已催单提醒提交结单（累计 ${totalNudges} 次），但看板 #${task.id} 仍停留在 in_progress（${verdict.reason}）。`,
            recommendation: "建议点击下方按钮自动释放旧锁并开干净新窗核验收口。",
            actions: [
              { id: "handover_new_window", label: "🚀 释放并开新窗核验" },
              { id: "dismiss", label: "忽略" },
            ],
          });
          ctx.store.appendTaskEvent(proj, sw, task, "zombie_escalated", verdict.reason, {
            escalatedCardId: card.id,
            lastActionAt: actionDoneAt,
            lastActionKind: "zombie_escalated",
          });
          if (isNew) ctx.notifyFn(`AI Supervisor · ${sw} 待核验收口`, card.title);
        } else {
          // Ambiguous mid-task silence before staleSilenceMinutes even after reaching nudge cap: wait cleanly instead of hijacking early.
          ctx.store.appendTaskEvent(proj, sw, task, "defer_wait", `已达催单次数上限 (${totalNudges}/${maxNudgesPerTask}) 但未满静默阈值 ${ctx.config.staleSilenceMinutes}m，暂缓换窗`, {
            lastActionAt: actionDoneAt,
            lastActionKind: "defer_wait",
          });
        }
      } else if (verdict.action === "escalate_human") {
        const { card, isNew } = ctx.store.upsertCard({
          dedupKey: `ai:${trackKey}`,
          severity: "warn",
          swarm: sw,
          project: proj,
          taskId: task.id,
          assignee: task.assignee,
          conversationId: entry.id,
          title: verdict.card_title || `${task.assignee} (#${task.id}) 需要批示`,
          summary: verdict.card_summary || verdict.reason,
          recommendation: verdict.recommendation || "查看原因后可一键续跑或换新窗接管。",
          actions: [
            { id: "reply_continue", label: "▶ 发「继续」" },
            { id: "handover_new_window", label: "🚀 换新窗接管" },
            { id: "dismiss", label: "忽略" },
          ],
        });
        ctx.store.appendTaskEvent(proj, sw, task, "escalate_human", verdict.reason, {
          escalatedCardId: card.id,
          lastActionAt: actionDoneAt,
          lastActionKind: "escalate_human",
        });
        if (isNew) {
          ctx.store.appendTimeline({ kind: "escalate", swarm: sw, taskId: task.id, summary: `上报人类：${card.title}` });
          ctx.notifyFn(`AI Supervisor · ${sw} 待确认`, card.title);
        }
        // Non-UI escalation card must NOT block downstream tasks (P0-7)
      }
    }
  }

  return {
    acted: uiActionsTaken > 0,
    uiActionsTaken,
    wantedForegroundLaunch,
    earlyReturn: null,
  };
}
