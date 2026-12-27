// Phase B: Wave relay spawning, step-cap blocked auto-requeue, and stale pre-assignment release.

import { isReviewRequired, isolationPolicy } from "../../board.js";
import { buildWorkerLaunchPrompt } from "../../launcher.js";
import { readRecentReservations, recordRecentReservations } from "../../launch_cli.js";
import { pushEvent } from "../../store.js";
import { isGitRepoWithHead, listMainDirtyFiles, verifyUpstreamLanded } from "../../worktree.js";
import { boardKey } from "../case_store.js";
import * as sidebarMatcher from "../sidebar_matcher.js";
import * as boardPolicy from "../board_policy.js";
import * as taskDiagnostics from "../task_diagnostics.js";

function isTimeoutFailure(res) {
  const code = String(res?.code || res?.error || "").toUpperCase();
  if (code === "LAUNCHER_TIMEOUT" || code.includes("TIMEOUT")) return true;
  return /timed?\s*out/i.test(String(res?.message || ""));
}

function getActivePendingWorkersInfo(ops, state, sidebarEntries, nowMs, sidebarPartial = false) {
  if (typeof boardPolicy.inspectBoardPendingWorkers === "function") {
    return boardPolicy.inspectBoardPendingWorkers(ops, state, sidebarEntries, nowMs, {
      ttlMs: 120_000,
      sidebarPartial,
    });
  }
  const activeWorkers = boardPolicy
    .activePendingLaunches(ops, state, nowMs, 95_000, { role: "worker" })
    .filter((p) => !p.role || p.role === "worker");
  return {
    activeWorkers,
    activeNames: new Set(activeWorkers.map((p) => String(p.name || "").trim().toLowerCase()).filter(Boolean)),
    count: activeWorkers.length,
    flaggedWorkers: [],
    hasFlaggedWait: false,
  };
}

export async function runWaveRelayPhase(
  ctx,
  {
    loadedBoards,
    sidebarEntries,
    sidebarByPid = null,
    perBoardActive,
    perBoardPending,
    nowMs,
    force,
    canLaunchForeground = true,
    globalActive = 0,
    maxUiActionsRemaining = 1,
  },
) {
  let uiActionsTaken = 0;
  let launchedCount = 0;
  let wantedForegroundLaunch = false;
  const maxBoardAgeHours = Number(ctx.config.maxBoardAgeHours ?? 6);

  for (const { store, state } of loadedBoards) {
    if (state.finishedAt) continue;
    const proj = state.project || null;
    const sw = state.swarm || "default";
    if (!ctx.isBoardManaged(proj, sw)) continue;
    const elig = boardPolicy.isEligibleAutoBoard(state, {
      nowMs,
      maxBoardAgeHours,
      ignoreTempProjects: ctx.ignoreTempProjects,
    });
    if (!elig.ok) continue; // NEVER auto-launch unstarted, stale (>6h), or /tmp demo boards

    const bKey = boardKey(proj, sw);
    const ops = ctx.store.readBoardOps(proj, sw);
    const boardBridge = typeof ctx.resolveBoardBridgeContext === "function"
      ? ctx.resolveBoardBridgeContext(ops, sidebarEntries, sidebarByPid)
      : { targetPid: null, targetBundleId: null, targetAppPath: null, bound: false, missing: false, sidebarEntries };
    const boardSidebarEntries = boardBridge.sidebarEntries;

    // ---- PURE-STORE MAINTENANCE (P1-3): Always runs even when canLaunchForeground === false ----
    // 1) Auto-requeue false-blocked step-cap / policy-deny checkpoint handoffs ONCE per task
    //    (releases stale locks owned ONLY by the same blocked assignee; never touches manager/peer locks!)
    const allTasks = state.tasks || [];
    if (typeof store?.update === "function") {
      const hasForeignLock = (taskObj, locksMap) => {
        const owner = String(taskObj.assignee || "").trim().toLowerCase();
        for (const l of Object.values(locksMap || {})) {
          if (l?.taskId !== taskObj.id) continue;
          const by = String(l.by || "").trim().toLowerCase();
          if (!by || !owner || by !== owner) return true;
        }
        return false;
      };
      const requeueCandidates = allTasks.filter((t) => {
        if (t.status !== "blocked") return false;
        if (hasForeignLock(t, state.locks)) return false;
        if (!taskDiagnostics.isStepCapHandoffBlocked(t)) return false;
        const cf = ctx.store.readTaskCase(proj, sw, t.id);
        if ((cf?.blockedRequeueCount || 0) >= 1) return false;
        return (t.dependsOn || []).every((id) => allTasks.find((x) => x.id === id)?.status === "done");
      });
      if (requeueCandidates.length > 0) {
        const requeued = [];
        await store.update((st) => {
          const nowIso = new Date().toISOString();
          for (const cand of requeueCandidates) {
            const target = (st.tasks || []).find((x) => x.id === cand.id);
            if (!target || target.status !== "blocked" || hasForeignLock(target, st.locks)) continue;
            const prev = target.assignee || "previous-worker";
            for (const [lp, li] of Object.entries(st.locks || {})) {
              if (li?.taskId === target.id && String(li.by || "").toLowerCase() === String(prev).toLowerCase()) {
                delete st.locks[lp];
                if (state.locks) delete state.locks[lp];
              }
            }
            target.status = "todo";
            target.assignee = null;
            target.updatedAt = nowIso;
            if (!Array.isArray(target.notes)) target.notes = [];
            target.notes.push({
              by: "supervisor",
              at: nowIso,
              text: `原窗口 ${prev} 仅因 120 步上限/单会话策略拦截停靠检查点并误标 blocked，Supervisor 已自动回退 todo（每任务限 1 次）由干净新窗接力。`,
            });
            cand.status = "todo";
            cand.assignee = null;
            cand.updatedAt = nowIso;
            requeued.push({ id: target.id, prev, task: cand });
          }
        });
        for (const rq of requeued) {
          const prevCase = ctx.store.readTaskCase(proj, sw, rq.id);
          ctx.store.appendTaskEvent(proj, sw, rq.task, "auto_requeue_step_cap", `原窗 ${rq.prev} 步数触顶/策略拦截误标 blocked，已自动回退 todo 交由新窗接力`, {
            blockedRequeueCount: (prevCase?.blockedRequeueCount || 0) + 1,
            lastActionAt: Date.now(),
          });
          ctx.store.clearCardsFor({ project: proj, swarm: sw, taskId: rq.id });
          ctx.store.appendTimeline({
            kind: "requeue_step_cap",
            swarm: sw,
            taskId: rq.id,
            summary: `识别到 #${rq.id} 仅为 120 步/策略拦截检查点交接（误标 blocked），已自动回退 todo 准备新窗接力`,
          });
        }
      }
    }

    // 1b) Surface genuine blocked tasks (e.g. upstream compile/architecture blockers) as actionable Supervisor cards
    //     so boards NEVER silently stall with an empty card list, and auto-clear once resolved.
    const activeBlockedIds = new Set();
    for (const blk of allTasks) {
      if (blk.status !== "blocked") continue;
      activeBlockedIds.add(blk.id);
      const dedupKey = `blocked_task:${bKey}#${blk.id}`;
      const latestNote = Array.isArray(blk.notes) && blk.notes.length ? String(blk.notes[blk.notes.length - 1]?.text || "").trim() : "";
      const blkSummary = latestNote || String(blk.result || "").trim() || `任务 #${blk.id} 处于 blocked 状态，需要介入处理。`;
      const handoffBrief = taskDiagnostics.buildHandoverFocusBrief({ task: blk, reason: blkSummary });
      const previewName = boardPolicy.nextFreshWorkerName(state, {
        role: "worker",
        swarm: sw,
        reservedNames: [...readRecentReservations(proj, sw), ...(ops.spawnedNames || [])],
        sidebarEntries: boardSidebarEntries,
        ops,
      });
      const copyPrompt = buildWorkerLaunchPrompt({
        name: previewName,
        role: "worker",
        project: proj,
        swarm: sw,
        focus: handoffBrief,
        mode: "cli",
        requireReview: isReviewRequired(state),
        isolationMode: isolationPolicy(state).mode,
        taskId: blk.id,
        taskTitle: blk.title || null,
      });
      const { isNew } = ctx.store.upsertCard({
        dedupKey,
        severity: "error",
        swarm: sw,
        project: proj,
        taskId: blk.id,
        assignee: blk.assignee || "",
        title: `#${blk.id} 已阻塞待处理（${blk.assignee || "unassigned"}）`,
        summary: blkSummary.slice(0, 420),
        recommendation: `解决外部阻塞后点下方「一键换新窗接管」，或在新窗执行 swarmctl claim --task ${blk.id} --takeover（--swarm "${sw}" --agent ${previewName}）。`,
        handoffBrief,
        copyPrompt,
        actions: [
          { id: "handover_new_window", label: "🚀 一键换新窗接管" },
          { id: "copy_prompt", label: "📋 复制接管提示词" },
          { id: "dismiss", label: "忽略" },
        ],
      });
      if (isNew) {
        ctx.notifyFn(`AI Supervisor · ${sw} 任务阻塞`, `#${blk.id} 阻塞：${blkSummary.slice(0, 120)}`);
      }
    }
    if (typeof ctx.store.readCards === "function" && typeof ctx.store.dismissCard === "function") {
      const staleBlkPrefix = `blocked_task:${bKey}#`;
      for (const c of ctx.store.readCards()) {
        if (String(c.dedupKey || "").startsWith(staleBlkPrefix) && !activeBlockedIds.has(c.taskId)) {
          ctx.store.dismissCard(c.id);
        }
      }
    }

    const candidateTodos = allTasks.filter((t) => {
      if (t.status !== "todo") return false;
      const a = String(t.assignee || "").trim().toLowerCase();
      if (a === "manager") return false;
      return (t.dependsOn || []).every((id) => allTasks.find((x) => x.id === id)?.status === "done");
    });
    const boardIsoMode = isolationPolicy(state).mode;
    const byTaskId = new Map(allTasks.map((t) => [t.id, t]));
    const hasUnmergedAncestorWorktree = (task) => {
      const seen = new Set();
      const stack = [...(task.dependsOn || [])];
      while (stack.length) {
        const id = stack.pop();
        if (seen.has(id)) continue;
        seen.add(id);
        const up = byTaskId.get(id);
        if (!up) continue;
        if (up.worktree && up.worktree.status !== "merged" && up.worktree.status !== "cancelled") return true;
        if (up.worktree && !up.worktree.noChanges && !up.mergeCommit && !up.worktree.mergeCommit) return true;
        for (const depId of up.dependsOn || []) stack.push(depId);
      }
      return false;
    };
    const needsUpCheck = proj && candidateTodos.some((t) => ((t.isolation || boardIsoMode) === "worktree" && (t.dependsOn?.length > 0)) || hasUnmergedAncestorWorktree(t));
    const gitInfo = needsUpCheck ? isGitRepoWithHead(proj) : null;
    const dirtyMain = gitInfo?.ok ? listMainDirtyFiles(proj) : [];
    const runnableTodoTasks = [];
    const upstreamBlockedTodos = [];
    for (const t of candidateTodos) {
      const effIso = t.isolation || boardIsoMode;
      if (((effIso === "worktree" && (t.dependsOn?.length > 0)) || hasUnmergedAncestorWorktree(t)) && gitInfo?.ok) {
        const up = verifyUpstreamLanded(proj, state, t, { gitInfo, dirtyMain });
        if (!up.ok) {
          upstreamBlockedTodos.push({ task: t, upstream: up });
          continue;
        }
      }
      runnableTodoTasks.push(t);
    }
    const upstreamCardKey = `upstream_unmerged:${bKey}`;
    if (upstreamBlockedTodos.length > 0) {
      const firstBlk = upstreamBlockedTodos[0];
      const blockedNums = upstreamBlockedTodos.map((b) => `#${b.task.id}`).join("、");
      const { isNew } = ctx.store.upsertCard({
        dedupKey: upstreamCardKey,
        severity: "warn",
        swarm: sw,
        project: proj,
        taskId: firstBlk.task.id,
        title: `看板「${sw}」暂停派发下游（前置未合入 main HEAD）`,
        summary: `${blockedNums} 等下游任务被阻断，禁止从旧 HEAD 切分 worktree：${firstBlk.upstream.detail}`,
        recommendation: "请先在主仓核验并提交未合入改动（或让前置 worktree 执行 swarmctl done 合流），随后即可自动解锁继续接力。",
        actions: [{ id: "dismiss", label: "知道了" }],
      });
      if (isNew) {
        ctx.store.appendTimeline({
          kind: "warn",
          swarm: sw,
          taskId: firstBlk.task.id,
          summary: `暂停派发 ${blockedNums}：${firstBlk.upstream.detail}`,
        });
      }
    } else if (typeof ctx.store.readCards === "function") {
      const staleCard = ctx.store.readCards().find((c) => c.dedupKey === upstreamCardKey);
      if (staleCard && typeof ctx.store.dismissCard === "function") {
        ctx.store.dismissCard(staleCard.id);
      }
    }
    if (!runnableTodoTasks.length) continue;

    // 2) P1-9: Unassign stale pre-assigned todo tasks REGARDLESS of claimableByFresh === 0,
    // sync in-memory state.tasks immediately, and release orphaned locks owned by the dead agent (even without taskId).
    const pendingInfo = getActivePendingWorkersInfo(ops, state, boardSidebarEntries, nowMs, Boolean(boardBridge.sidebarPartial));
    const activePendingWorkerNames = pendingInfo.activeNames;
    const preAssignedTodos = runnableTodoTasks.filter((t) => Boolean(String(t.assignee || "").trim()));
    if (preAssignedTodos.length > 0 && typeof store?.update === "function") {
      const staleTaskIds = [];
      const deadAssignees = new Set();
      for (const t of preAssignedTodos) {
        const oldAssignee = String(t.assignee || "").trim();
        if (!oldAssignee) continue;
        // Protect freshly reserved handover targets currently booting in pendingLaunches
        if (activePendingWorkerNames.has(oldAssignee.toLowerCase())) continue;
        const holdsInProgress = allTasks.some((x) => x.status === "in_progress" && x.assignee === oldAssignee);
        if (holdsInProgress) continue;
        const matchRes = sidebarMatcher.matchSidebarForAssignee(boardSidebarEntries, oldAssignee, ops.conversationIdByAgent);
        if (matchRes?.entry?.is_in_progress || matchRes?.entry?.is_flagged) continue;
        const ag = state.agents?.[oldAssignee];
        const lastSeenMs = Date.parse(ag?.lastSeen || "") || 0;
        const taskUpdatedMs = Date.parse(t.updatedAt || "") || 0;
        // Never unassign a brand-new reservation (< 120s old) for an agent that hasn't joined yet unless forced
        if (!ag && !force && taskUpdatedMs > 0 && nowMs - taskUpdatedMs < 120_000) continue;
        const isStaleOrOffline = !ag || ag.status === "offline" || force || (lastSeenMs > 0 && nowMs - lastSeenMs >= 120_000);
        if (isStaleOrOffline) {
          staleTaskIds.push(t.id);
          deadAssignees.add(oldAssignee);
        }
      }
      if (staleTaskIds.length > 0) {
        const releasedList = [];
        let unlockedOrphanLocks = 0;
        await store.update((st) => {
          const nowIso = new Date().toISOString();
          for (const tid of staleTaskIds) {
            const target = (st.tasks || []).find((x) => x.id === tid);
            if (!target || target.status !== "todo" || !target.assignee) continue;
            const prev = target.assignee;
            target.assignee = null;
            target.updatedAt = nowIso;
            if (!Array.isArray(target.notes)) target.notes = [];
            target.notes.push({
              by: "supervisor",
              at: nowIso,
              text: `原预指派的 ${prev} 已停流/离线，Supervisor 已自动解除 #${target.id} 预指派以便新窗直接认领。`,
            });
            // Immediately sync updated task into in-memory state.tasks
            const memTask = allTasks.find((x) => x.id === tid);
            if (memTask) {
              memTask.assignee = null;
              memTask.updatedAt = nowIso;
            }
            releasedList.push(`#${target.id}(原 ${prev})`);
          }
          // Also release orphaned file locks owned by deadAssignees even if lock lacks taskId
          for (const deadAg of deadAssignees) {
            const stillHoldsInProg = (st.tasks || []).some((x) => x.status === "in_progress" && x.assignee === deadAg);
            if (stillHoldsInProg) continue;
            for (const [lockPath, lockInfo] of Object.entries(st.locks || {})) {
              if (lockInfo?.by === deadAg) {
                delete st.locks[lockPath];
                if (state.locks) delete state.locks[lockPath];
                unlockedOrphanLocks++;
              }
            }
          }
        });
        if (releasedList.length > 0) {
          ctx.store.appendTimeline({
            kind: "unassign_stale_todo",
            swarm: sw,
            summary: `已自动解除离线预指派 ${releasedList.join("、")}${unlockedOrphanLocks ? `（并释放 ${unlockedOrphanLocks} 个孤立文件锁）` : ""}，避免新窗空转 [SWARM_IDLE]`,
          });
        }
      }
    }

    // ---- FOREGROUND LAUNCH DECISION ----
    const claimableTodos = runnableTodoTasks
      .filter((t) => !t.assignee)
      .sort((a, b) => {
        const ha = taskDiagnostics.isCheckpointHandoverTask(a) ? 1 : 0;
        const hb = taskDiagnostics.isCheckpointHandoverTask(b) ? 1 : 0;
        return hb - ha || a.id - b.id;
      });
    const claimableByFresh = claimableTodos.length;
    const priorityHandoverTask = claimableTodos.find((t) => taskDiagnostics.isCheckpointHandoverTask(t)) || null;
    // P1-9: Count only worker-role pending launches (plus live/flagged unclaimed chats in sidebar)
    const pendingCount = pendingInfo.count;
    const effectiveRunnable = Math.max(0, claimableByFresh - pendingCount);
    if (effectiveRunnable <= 0) continue;

    const upsertQueuedHandoverCard = (slotReason) => {
      if (!priorityHandoverTask) return;
      const handoffBrief = taskDiagnostics.buildHandoverFocusBrief({ task: priorityHandoverTask });
      const previewName = boardPolicy.nextFreshWorkerName(state, {
        role: "worker",
        swarm: sw,
        reservedNames: [...readRecentReservations(proj, sw), ...(ops.spawnedNames || [])],
        sidebarEntries: boardSidebarEntries,
        ops,
      });
      const copyPrompt = buildWorkerLaunchPrompt({
        name: previewName,
        role: "worker",
        project: proj,
        swarm: sw,
        focus: handoffBrief,
        mode: "cli",
        requireReview: isReviewRequired(state),
        isolationMode: isolationPolicy(state).mode,
        taskId: priorityHandoverTask.id,
        taskTitle: priorityHandoverTask.title || null,
      });
      ctx.store.upsertCard({
        dedupKey: `handover_queued:${bKey}#${priorityHandoverTask.id}`,
        severity: "warn",
        swarm: sw,
        project: proj,
        taskId: priorityHandoverTask.id,
        assignee: "",
        title: `#${priorityHandoverTask.id} 检查点待接力（${slotReason}）`,
        summary: handoffBrief.slice(0, 340),
        recommendation: "并发槽位空出后将自动开干净新窗携带交接上下文续接；如需立刻续跑可点击下方插队开新窗或一键复制接力提示词。",
        handoffBrief,
        copyPrompt,
        actions: [
          { id: "handover_new_window", label: "🚀 立即开干净新窗接力" },
          { id: "copy_prompt", label: "📋 复制交接提示词" },
          { id: "dismiss", label: "忽略" },
        ],
      });
    };

    // Anti-avalanche guard 1: If any freshly launched worker on this board is still unclaimed AND flagged in Gemini
    // (e.g. waiting on OS folder permission or manual tool confirmation), freeze further auto-spawns immediately.
    const approvalCardKey = `approval_wait:${bKey}`;
    if (pendingInfo.hasFlaggedWait) {
      const namesStr = pendingInfo.flaggedWorkers.map((w) => w.name).join("、");
      const { isNew } = ctx.store.upsertCard({
        dedupKey: approvalCardKey,
        severity: "warn",
        swarm: sw,
        project: proj,
        title: `看板「${sw}」有新窗等待授权，已暂停继续自动开窗`,
        summary: `已拉起的新窗口（${namesStr}）尚未认领任务并在 Gemini 中触发红旗等待确认（常见为文件夹访问权限弹窗），避免重复开出多个同类弹窗窗口已自动暂停接力。`,
        recommendation: "请在 Gemini 中处理该窗口的授权/确认弹窗后等待其认领任务，随后会自动恢复接力。",
        actions: [{ id: "dismiss", label: "知道了" }],
      });
      if (isNew) {
        ctx.store.appendTimeline({
          kind: "warn",
          swarm: sw,
          summary: `检测到 ${namesStr} 等待 Gemini 授权确认，已暂停继续自动开新窗防堆积`,
        });
      }
      if (typeof ctx._noteSkip === "function") ctx._noteSkip("pending_flagged_wait");
      continue;
    } else if (typeof ctx.store.readCards === "function") {
      const staleWaitCard = ctx.store.readCards().find((c) => c.dedupKey === approvalCardKey);
      if (staleWaitCard && typeof ctx.store.dismissCard === "function") {
        ctx.store.dismissCard(staleWaitCard.id);
      }
    }

    // Anti-avalanche guard 2: Cap concurrent unclaimed booting workers per board (default 2) so slow startups never pile up 4-5+ extra windows.
    const maxUnclaimedPending = Math.max(1, Number(ctx.config.maxUnclaimedPendingPerBoard ?? 2));
    if (pendingCount >= maxUnclaimedPending) {
      if (typeof ctx._noteSkip === "function") ctx._noteSkip("pending_boot_cap");
      continue;
    }

    const boardActive = perBoardActive[bKey] || 0;
    if (boardActive >= ctx.config.maxPerBoardWorkers) {
      upsertQueuedHandoverCard(`本看板并发 ${boardActive}/${ctx.config.maxPerBoardWorkers}`);
      if (typeof ctx._noteSkip === "function") ctx._noteSkip("board_concurrency_cap");
      continue;
    }
    if (globalActive + launchedCount >= ctx.config.maxGlobalWorkers) {
      upsertQueuedHandoverCard(`全局并发 ${globalActive + launchedCount}/${ctx.config.maxGlobalWorkers}`);
      if (typeof ctx._noteSkip === "function") ctx._noteSkip("global_concurrency_cap");
      continue;
    }

    const boardRespawnCap = boardPolicy.effectiveBoardRespawnCap(state, ctx.config.maxRespawnsPerBoard);
    if ((ops.respawnCount || 0) >= boardRespawnCap) {
      ctx.store.upsertCard({
        dedupKey: `respawncap:${bKey}`,
        severity: "warn",
        swarm: sw,
        project: proj,
        title: `看板「${sw}」自动开窗已达 ${boardRespawnCap} 次上限`,
        summary: `当前仍有 ${effectiveRunnable} 个待领任务，但已触达单看板自动开窗安全上限，暂停继续自动开新窗。`,
        recommendation: "确认看板无死循环后，可点击下方按钮重置开窗计数继续接力。",
        actions: [
          { id: "reset_respawn_cap", label: "🔄 重置开窗上限继续跑" },
          { id: "dismiss", label: "忽略" },
        ],
      });
      continue;
    }
    if (!force && ops.lastRespawnAt && Date.now() - ops.lastRespawnAt < ctx.config.respawnCooldownSec * 1000) continue;

    if (uiActionsTaken >= maxUiActionsRemaining) continue;

    // P1-3: Only gate actual foreground window spawning on canLaunchForeground, and log clearly as idle-defer (not concurrency_cap!)
    if (boardBridge.missing) continue;
    if (!canLaunchForeground) {
      wantedForegroundLaunch = true;
      if (typeof ctx._noteSkip === "function") ctx._noteSkip("wave_relay_wait_user_idle");
      continue;
    }

    if (ctx.isLaunchBusyFn()) continue;

    const recent = [...readRecentReservations(proj, sw), ...(ops.spawnedNames || [])];
    const nextName = boardPolicy.nextFreshWorkerName(state, { role: "worker", swarm: sw, reservedNames: recent, sidebarEntries: boardSidebarEntries, ops });

    // Always atomically reserve a concrete runnable task (preferring checkpoint handover tasks first)
    // so every launched window receives explicit `taskId` + `taskTitle` and Gemini App's background
    // auto-titler automatically puts `T<NN>` into the sidebar conversation title!
    const targetHandoverTask = priorityHandoverTask;
    const targetLaunchTask = targetHandoverTask || claimableTodos[0] || null;
    const handoverFocus = targetHandoverTask
      ? taskDiagnostics.buildHandoverFocusBrief({ task: targetHandoverTask })
      : null;
    let reservedTaskId = null;

    ctx.setLaunchBusyFn(true);
    try {
      if (targetLaunchTask && typeof store?.update === "function") {
        await store.update((st) => {
          const t = (st.tasks || []).find((x) => x.id === targetLaunchTask.id);
          if (!t || t.status !== "todo" || t.assignee) return;
          t.assignee = nextName;
          t.updatedAt = new Date().toISOString();
          pushEvent(
            st,
            "supervisor",
            "task_reserved",
            targetHandoverTask
              ? `supervisor reserved checkpoint handover #${t.id} for ${nextName}`
              : `supervisor reserved runnable #${t.id} for ${nextName}`,
          );
          reservedTaskId = t.id;
        });
        if (reservedTaskId != null) {
          targetLaunchTask.assignee = nextName;
        }
      }

      const workerSpec = reservedTaskId != null
        ? {
            name: nextName,
            role: "worker",
            mode: "cli",
            taskId: reservedTaskId,
            taskTitle: targetLaunchTask?.title || null,
            ...(handoverFocus ? { focus: handoverFocus } : {}),
          }
        : { name: nextName, role: "worker", mode: "cli" };

      const res = await ctx.launchFn({
        workers: [workerSpec],
        project: proj,
        swarm: sw,
        mode: "cli",
        autoSend: true,
        autoRename: false,
        returnToPreviousChat: true,
        requireReview: isReviewRequired(state),
        isolationMode: isolationPolicy(state).mode,
        targetPid: boardBridge.targetPid,
        targetBundleId: boardBridge.targetBundleId,
        targetAppPath: boardBridge.targetAppPath,
      });
      const doneAt = Date.now();
      if (res.ok) {
        const convId = res.results?.[0]?.conversationId || null;
        ops.respawnCount = (ops.respawnCount || 0) + 1;
        ops.lastRespawnAt = doneAt;
        ops.idleSince = null;
        ops.spawnedNames = [...(ops.spawnedNames || []), nextName];
        if (convId) {
          ops.conversationIdByAgent[nextName] = convId;
          ops.conversationBoundAtByAgent = ops.conversationBoundAtByAgent || {};
          ops.conversationBoundAtByAgent[nextName] = doneAt;
        }
        ops.pendingLaunches = [
          ...(ops.pendingLaunches || []),
          {
            name: nextName,
            at: doneAt,
            conversationId: convId,
            role: "worker",
            ...(reservedTaskId != null ? { taskId: reservedTaskId } : {}),
          },
        ];
        ctx.store.writeBoardOps(proj, sw, ops);
        recordRecentReservations(proj, sw, [nextName]);
        if (reservedTaskId != null) {
          ctx.store.clearCardsFor({ project: proj, swarm: sw, taskId: reservedTaskId });
        }
        ctx.store.appendTimeline({
          kind: targetHandoverTask && reservedTaskId != null ? "handover" : "wave_relay",
          swarm: sw,
          ...(reservedTaskId != null ? { taskId: reservedTaskId } : {}),
          summary:
            targetHandoverTask && reservedTaskId != null
              ? `检查点接力 #${reservedTaskId}，已自动开干净新窗「${nextName}」携带交接上下文续接`
              : `新波次已解锁 (${effectiveRunnable} 项待领)，自动开干净新窗「${nextName}」认领 #${reservedTaskId ?? "?"}`,
        });
        uiActionsTaken++;
        launchedCount++;
        perBoardActive[bKey] = boardActive + 1;
        if (perBoardPending) perBoardPending[bKey] = pendingCount + 1;
      } else if (res.code === "USER_KEYBOARD_ACTIVE") {
        // Polite defer when keyboard is active; roll back any reservation cleanly so next idle tick retries.
        if (reservedTaskId != null && typeof store?.update === "function") {
          await store.update((st) => {
            const t = (st.tasks || []).find((x) => x.id === reservedTaskId);
            if (t && t.status === "todo" && t.assignee === nextName) {
              t.assignee = null;
              t.updatedAt = new Date().toISOString();
            }
          });
          if (targetLaunchTask) targetLaunchTask.assignee = null;
        }
        wantedForegroundLaunch = true;
        if (typeof ctx._noteSkip === "function") ctx._noteSkip("user_keyboard_active");
      } else if (isTimeoutFailure(res)) {
        // P1-9: Post-timeout ghost protection during wave relay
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
          {
            name: nextName,
            at: doneAt,
            conversationId: convId,
            role: "worker",
            status: "timeout_uncertain",
            ...(reservedTaskId != null ? { taskId: reservedTaskId } : {}),
          },
        ];
        ctx.store.writeBoardOps(proj, sw, ops);
        recordRecentReservations(proj, sw, [nextName]);
        ctx.store.appendTimeline({
          kind: "warn",
          swarm: sw,
          ...(reservedTaskId != null ? { taskId: reservedTaskId } : {}),
          summary: `自动开窗「${nextName}」超时 (${res.code || "LAUNCHER_TIMEOUT"})，已登记幽灵追踪防双开与重名`,
        });
      } else {
        if (reservedTaskId != null && typeof store?.update === "function") {
          await store.update((st) => {
            const t = (st.tasks || []).find((x) => x.id === reservedTaskId);
            if (t && t.status === "todo" && t.assignee === nextName) {
              t.assignee = null;
              t.updatedAt = new Date().toISOString();
            }
          });
          if (targetLaunchTask) targetLaunchTask.assignee = null;
        }
        ops.lastRespawnAt = doneAt;
        ctx.store.writeBoardOps(proj, sw, ops);
        ctx.store.appendTimeline({
          kind: "warn",
          swarm: sw,
          ...(reservedTaskId != null ? { taskId: reservedTaskId } : {}),
          summary: `自动开窗「${nextName}」失败 (${res.code || "FAILED"})，进入冷却`,
        });
      }
    } finally {
      ctx.setLaunchBusyFn(false);
    }
  }

  return { acted: uiActionsTaken > 0, uiActionsTaken, wantedForegroundLaunch };
}
