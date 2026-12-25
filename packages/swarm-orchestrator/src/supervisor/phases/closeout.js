// Phase C: 90% -> 100% Manager / Reviewer closeout briefing synthesis & auto-wakeup.

import { readRecentReservations, recordRecentReservations } from "../../launch_cli.js";
import { boardKey } from "../case_store.js";
import {
  buildCloseoutBriefingPrompt,
  buildDeterministicCloseoutBriefing,
  callRelayLlm,
} from "../llm_client.js";
import {
  closeoutContextFingerprint,
  evaluateCloseoutReadiness,
  readGitBrief,
} from "../board_policy.js";

function isTimeoutFailure(res) {
  const code = String(res?.code || res?.error || "").toUpperCase();
  if (code === "LAUNCHER_TIMEOUT" || code.includes("TIMEOUT")) return true;
  return /timed?\s*out/i.test(String(res?.message || ""));
}

function isTransientLaunchDefer(res) {
  const code = String(res?.code || res?.error || "").toUpperCase();
  return (
    code === "USER_KEYBOARD_ACTIVE" ||
    code === "LAUNCHER_BUSY" ||
    code === "BUSY" ||
    code === "LAUNCH_IN_PROGRESS" ||
    Boolean(res?.busy)
  );
}

function nextFreshManagerName(state, sw, { reservedNames = [], sidebarEntries = [] } = {}) {
  const prefix = `${sw || "default"}-mgr-`;
  const prefixLow = prefix.toLowerCase();
  let maxIdx = 0;

  const scan = (raw) => {
    const clean = String(raw || "").trim().toLowerCase();
    if (!clean) return;
    const idx = clean.indexOf(prefixLow);
    if (idx >= 0) {
      const rest = clean.slice(idx + prefixLow.length);
      const m = rest.match(/^(\d+)(?:[^0-9]|$)/);
      if (m) {
        const n = Number(m[1]);
        if (Number.isFinite(n) && n > maxIdx) maxIdx = n;
      }
    }
  };

  for (const [k, a] of Object.entries(state?.agents || {})) {
    scan(k);
    if (a?.name) scan(a.name);
  }
  for (const t of state?.tasks || []) {
    if (t?.assignee) scan(t.assignee);
  }
  for (const r of reservedNames || []) scan(r);
  for (const e of sidebarEntries || []) scan(e?.title || "");

  return `${prefix}${maxIdx + 1}`;
}

function managerFailureBackoffSec(failCount, baseCooldownSec = 900) {
  const base = Math.max(120, Number(baseCooldownSec) || 900);
  if (failCount <= 0) return base;
  if (failCount === 1) return Math.min(base, 120);
  if (failCount === 2) return Math.min(base, 300);
  return base;
}

export async function synthesizeCloseoutBriefing(ctx, state, reason) {
  const gitStat = readGitBrief(state.project, "stat");
  const fallback = buildDeterministicCloseoutBriefing(state, reason, gitStat);
  if (!ctx.config.llm.enabled || !ctx.config.llm.configured) return fallback;

  const prompt = buildCloseoutBriefingPrompt(fallback);

  const aiText = await callRelayLlm(
    ctx.config.llm,
    [{ role: "user", content: prompt }],
    { baseMaxTokens: 500, fetchFn: ctx.fetchFn },
  );
  const cleaned = String(aiText || "").replace(/<think>[\s\S]*?<\/think>/gi, "").trim();
  return cleaned.length >= 40 ? cleaned.slice(0, 1450) : fallback;
}

export async function wakeManagerForBoard(
  ctx,
  project,
  swarm,
  { force = true, customReason = "手动唤醒收官 Manager", projectBoards = null } = {},
) {
  // P1-8 CRITICAL: Acquire launchBusy synchronously BEFORE any await (openStoreFn / store.view / synthesizeCloseoutBriefing)
  // so concurrent auto/manual triggers can NEVER double-launch duplicate managers (e.g. two demo-app mgr-3 windows 15s apart).
  if (ctx.isLaunchBusyFn()) {
    return { ok: false, error: "launch_in_progress", message: "当前正在拉起窗口，请几秒后再试。" };
  }
  ctx.setLaunchBusyFn(true);
  try {
    const store = await ctx.openStoreFn(swarm, project);
    const state = await store.view();
    if (state.finishedAt && !force) {
      return { ok: false, error: "already_finished", message: "该看板已结项。" };
    }
    const proj = state.project || project;
    const sw = state.swarm || swarm;
    const ops = ctx.store.readBoardOps(proj, sw);
    const boardBridge = typeof ctx.resolveBoardBridgeContext === "function"
      ? ctx.resolveBoardBridgeContext(ops, ctx.lastSidebarEntries || [])
      : { targetPid: null, targetBundleId: null, targetAppPath: null, bound: false, missing: false, sidebarEntries: ctx.lastSidebarEntries || [] };
    if (boardBridge.missing) {
      return { ok: false, error: "target_gemini_not_running", message: "当前看板绑定的目标 Gemini 实例未运行，请先打开对应 Gemini 或在看板重新选择目标窗口。" };
    }
    const reservedNames = [
      ...readRecentReservations(proj, sw),
      ...(ops.managerNames || []),
      ...(ops.spawnedNames || []),
    ];
    const mgrName = nextFreshManagerName(state, sw, {
      reservedNames,
      sidebarEntries: boardBridge.sidebarEntries,
    });

    const pBoards = Array.isArray(projectBoards)
      ? projectBoards
      : (ctx.lastBoardStates || [])
          .filter((b) => b && (b.project || null) === (proj || null))
          .map((b) => ({ swarm: b.swarm || "default", finished: Boolean(b.finished) }));
    const wakeFp = closeoutContextFingerprint(state, pBoards);

    const briefing = await ctx.synthesizeCloseoutBriefing(state, customReason);

    const res = await ctx.launchManagerFn({
      name: mgrName,
      project: proj,
      swarm: sw,
      briefing,
      reason: customReason,
      autoSend: true,
      autoRename: false,
      returnToPreviousChat: true,
      ignoreKeyboardGuard: Boolean(force),
      targetPid: boardBridge.targetPid,
      targetBundleId: boardBridge.targetBundleId,
      targetAppPath: boardBridge.targetAppPath,
    });

    if (res.ok) {
      const doneAt = Date.now();
      const convId = res.results?.[0]?.conversationId || null;
      ops.managerWakeups = (ops.managerWakeups || 0) + 1;
      ops.lastManagerWakeAt = doneAt;
      ops.managerWakeFailCount = 0;
      ops.managerTransientDeferUntil = 0;
      ops.idleSince = null;
      // P1-8: Update fingerprint on manual wakeManagerForBoard too so auto Phase C won't immediately double-wake
      ops.wakeFingerprint = wakeFp;
      ops.lastManagerWakeFingerprint = wakeFp;
      ops.managerNames = [...new Set([...(ops.managerNames || []), mgrName])];
      ops.spawnedNames = [...(ops.spawnedNames || []), mgrName];
      if (convId) {
        ops.conversationIdByAgent[mgrName] = convId;
        ops.conversationBoundAtByAgent = ops.conversationBoundAtByAgent || {};
        ops.conversationBoundAtByAgent[mgrName] = doneAt;
      }
      ops.pendingLaunches = [...(ops.pendingLaunches || []), { name: mgrName, at: doneAt, conversationId: convId, role: "manager" }];
      ctx.store.writeBoardOps(proj, sw, ops);
      recordRecentReservations(proj, sw, [mgrName]);
      ctx.store.clearCardsFor({ project: proj, swarm: sw });
      ctx.store.appendTimeline({
        kind: "wake_manager",
        swarm: sw,
        summary: `已拉起收官 Manager「${mgrName}」(${customReason})`,
      });
      ctx.notifyFn(`AI Supervisor · 已唤醒收官 Manager`, `看板「${sw}」已开启 ${mgrName} 执行最后核查与结项。`);
    } else if (isTransientLaunchDefer(res)) {
      // Polite transient defer (USER_KEYBOARD_ACTIVE / busy): short 60s retry without bumping failCount or lastManagerWakeAt!
      ops.managerTransientDeferUntil = Date.now() + 60_000;
      ctx.store.writeBoardOps(proj, sw, ops);
      if (typeof ctx._noteSkip === "function") {
        ctx._noteSkip(res.code === "USER_KEYBOARD_ACTIVE" ? "user_keyboard_active" : "manager_launch_busy");
      }
    } else {
      const failAt = Date.now();
      ops.lastManagerWakeAt = failAt;
      ops.managerWakeFailCount = (ops.managerWakeFailCount || 0) + 1;
      ops.managerTransientDeferUntil = 0;
      if (isTimeoutFailure(res)) {
        const convId = res.results?.[0]?.conversationId || null;
        ops.managerNames = [...new Set([...(ops.managerNames || []), mgrName])];
        ops.spawnedNames = [...(ops.spawnedNames || []), mgrName];
        if (convId) {
          ops.conversationIdByAgent[mgrName] = convId;
          ops.conversationBoundAtByAgent = ops.conversationBoundAtByAgent || {};
          ops.conversationBoundAtByAgent[mgrName] = failAt;
        }
        ops.pendingLaunches = [
          ...(ops.pendingLaunches || []),
          { name: mgrName, at: failAt, conversationId: convId, role: "manager", status: "timeout_uncertain" },
        ];
        recordRecentReservations(proj, sw, [mgrName]);
      }
      if (!force && ops.managerWakeFailCount >= 2) {
        ops.managerCapEscalated = true;
        ops.managerWakeups = Math.max(ops.managerWakeups || 0, ctx.config.maxManagerWakeupsPerBoard);
        ctx.store.upsertCard({
          dedupKey: `mgrfail:${boardKey(proj, sw)}`,
          severity: "warn",
          swarm: sw,
          project: proj,
          title: `看板「${sw}」自动唤醒收官 Manager 连续失败`,
          summary: `连续 ${ops.managerWakeFailCount} 次拉起失败（${res.message || res.code || "FAILED"}），为避免反复抢占前台窗口焦点，已暂停自动唤醒。`,
          recommendation: "请检查 Gemini App 窗口是否正常展开，随后手动点击下方按钮唤醒或直接完成结项。",
          actions: [
            { id: "wake_manager", label: "👑 手动唤醒收官 Manager" },
            { id: "dismiss", label: "忽略" },
          ],
        });
      }
      const nextBackoffSec = managerFailureBackoffSec(ops.managerWakeFailCount, ctx.config.managerWakeupCooldownSec);
      ctx.store.writeBoardOps(proj, sw, ops);
      ctx.store.appendTimeline({
        kind: "warn",
        swarm: sw,
        summary: `拉起收官 Manager「${mgrName}」失败 (第 ${ops.managerWakeFailCount} 次): ${res.message || res.code}，进入 ${nextBackoffSec}s 退避冷却`,
      });
    }
    return { ...res, managerName: mgrName, briefing };
  } finally {
    ctx.setLaunchBusyFn(false);
  }
}

export async function runCloseoutPhase(
  ctx,
  {
    loadedBoards,
    sidebarEntries,
    sidebarByPid = null,
    nowMs,
    force,
    canLaunchForeground,
    maxUiActionsRemaining = 1,
  },
) {
  let uiActionsTaken = 0;
  let wantedForegroundLaunch = false;

  for (const { state } of loadedBoards) {
    if (state.finishedAt) continue;
    const proj = state.project || null;
    const sw = state.swarm || "default";
    if (!ctx.isBoardManaged(proj, sw)) continue;
    const ops = ctx.store.readBoardOps(proj, sw);
    const boardBridge = typeof ctx.resolveBoardBridgeContext === "function"
      ? ctx.resolveBoardBridgeContext(ops, sidebarEntries, sidebarByPid)
      : { targetPid: null, targetBundleId: null, targetAppPath: null, bound: false, missing: false, sidebarEntries };
    if (boardBridge.missing) continue;
    const boardSidebarEntries = boardBridge.sidebarEntries;
    const projectBoards = loadedBoards
      .map((b) => b.state)
      .filter((s) => s && (s.project || null) === proj)
      .map((s) => ({ swarm: s.swarm || "default", finished: Boolean(s.finishedAt) }));
    const wakeFp = closeoutContextFingerprint(state, projectBoards);
    const prevFp = ops.lastManagerWakeFingerprint || ops.wakeFingerprint;

    // Re-arm the manager wakeup budget whenever the board's situation materially changed since the last wakeup
    if ((ops.managerWakeups || 0) >= ctx.config.maxManagerWakeupsPerBoard && prevFp && prevFp !== wakeFp) {
      ops.managerWakeups = 0;
      ops.managerCapEscalated = false;
      ops.lastManagerWakeAt = 0;
      ops.managerWakeFailCount = 0;
      ops.managerTransientDeferUntil = 0;
      ops.idleSince = null;
      ops.wakeFingerprint = wakeFp;
      ops.lastManagerWakeFingerprint = wakeFp;
      ctx.store.writeBoardOps(proj, sw, ops);
      ctx.store.clearCardsFor({ project: proj, swarm: sw });
      ctx.store.appendTimeline({
        kind: "rearm_manager",
        swarm: sw,
        summary: "看板局面已变化（任务状态变动或同项目前置看板已结项），已重置收官 Manager 唤醒额度",
      });
    } else if (!prevFp && (ops.managerWakeups || 0) > 0) {
      ops.wakeFingerprint = wakeFp;
      ops.lastManagerWakeFingerprint = wakeFp;
      ctx.store.writeBoardOps(proj, sw, ops);
    }

    // Exponential backoff on Manager failures (120s -> 300s -> 900s) instead of flat 900s penalty on 1st failure
    const effectiveCooldownSec = managerFailureBackoffSec(
      ops.managerWakeFailCount || 0,
      ctx.config.managerWakeupCooldownSec,
    );

    const check = evaluateCloseoutReadiness(state, {
      sidebarEntries: boardSidebarEntries,
      ops,
      nowMs,
      projectBoards,
      managerIdleWaitSec: force ? 0 : ctx.config.managerIdleWaitSec,
      managerWakeupCooldownSec: effectiveCooldownSec,
      maxManagerWakeupsPerBoard: ctx.config.maxManagerWakeupsPerBoard,
      ignoreTempProjects: ctx.ignoreTempProjects,
    });

    if (check.shouldMarkIdle && !ops.idleSince) {
      ops.idleSince = nowMs;
      ctx.store.writeBoardOps(proj, sw, ops);
    } else if (check.reason === "tasks_in_progress" || check.reason === "sidebar_agent_streaming") {
      if (ops.idleSince) {
        ops.idleSince = null;
        ctx.store.writeBoardOps(proj, sw, ops);
      }
    } else if (check.capReached && !ops.managerCapEscalated) {
      ops.managerCapEscalated = true;
      ctx.store.writeBoardOps(proj, sw, ops);
      ctx.store.upsertCard({
        dedupKey: `mgrcap:${boardKey(proj, sw)}`,
        severity: "warn",
        swarm: sw,
        project: proj,
        title: `看板「${sw}」收官 Manager 已达 ${ctx.config.maxManagerWakeupsPerBoard} 次上限`,
        summary: `${check.triggerReason}。为防反复拉起消耗额度，已暂停自动唤醒。`,
        recommendation: "请检查最后收尾状态，或点击下方按钮再手动唤醒一次收官 Manager。",
        actions: [
          { id: "wake_manager", label: "👑 再唤醒收官 Manager" },
          { id: "dismiss", label: "忽略" },
        ],
      });
      ctx.notifyFn(`AI Supervisor · ${sw} 待终验确认`, "收官 Manager 唤醒达上限，请前往 Dashboard 核查。");
    } else if (check.ready) {
      if (!force && ops.managerTransientDeferUntil && nowMs < ops.managerTransientDeferUntil) {
        continue;
      }
      if (!canLaunchForeground) {
        wantedForegroundLaunch = true;
        continue;
      }
      if (uiActionsTaken >= maxUiActionsRemaining) continue;
      const wake = await ctx.wakeManagerForBoard(proj, sw, {
        force: false,
        customReason: check.triggerReason,
        projectBoards,
      });
      if (wake.ok) {
        uiActionsTaken++;
      } else if (wake.code === "USER_KEYBOARD_ACTIVE") {
        wantedForegroundLaunch = true;
      }
    }
  }

  return { acted: uiActionsTaken > 0, uiActionsTaken, wantedForegroundLaunch };
}
