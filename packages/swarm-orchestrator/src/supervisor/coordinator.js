// Main SwarmSupervisor Coordinator orchestrating lifecycle, dashboard state, and Phases A/B/C.

import fs from "node:fs";
import path from "node:path";
import { SwarmStore, followMove, listProjects, listSwarms, swarmHome } from "../store.js";
import { isolationPolicy } from "../board.js";
import {
  launchDesktopWorkers,
  launchManagerCloseoutWindow,
  normalizeBridgeAttachedInstances,
  resolveTargetGeminiSpec,
} from "../launcher.js";
import { DEFAULT_AX_CONFIG_PATH } from "./constants.js";
import { loadSupervisorConfig, saveSupervisorOverride } from "./config.js";
import { SupervisorCaseStore, boardKey } from "./case_store.js";
import { AxBridgeClient } from "./ax_client.js";
import { matchSidebarForAssignee } from "./sidebar_matcher.js";
import * as boardPolicy from "./board_policy.js";
import { buildHandoverFocusBrief, decideInterruptedTask as decideInterruptedTaskImpl } from "./task_diagnostics.js";
import {
  launchHandoverWorker,
  releaseTaskForHandover,
  runRecoveryPhase,
} from "./phases/recovery.js";
import { runWaveRelayPhase } from "./phases/wave_relay.js";
import {
  runCloseoutPhase,
  synthesizeCloseoutBriefing as synthesizeCloseoutBriefingImpl,
  wakeManagerForBoard as wakeManagerForBoardImpl,
} from "./phases/closeout.js";

const MAX_TRACKING_MAP_ENTRIES = 500;

export class SwarmSupervisor {
  constructor({
    homeDir = swarmHome(),
    axConfigPath = process.env.SWARM_AX_CONFIG || DEFAULT_AX_CONFIG_PATH,
    launchFn = launchDesktopWorkers,
    launchManagerFn = launchManagerCloseoutWindow,
    notifyFn = () => {},
    isLaunchBusyFn = () => false,
    setLaunchBusyFn = () => {},
    fetchFn = fetch,
    listBoardsFn = null,
    openStoreFn = null,
    bridgeClient = null,
    ignoreTempProjects = true,
    listWorktreeProcessesFn = null,
  } = {}) {
    this.homeDir = homeDir;
    this.ignoreTempProjects = Boolean(ignoreTempProjects);
    this.listWorktreeProcessesFn = listWorktreeProcessesFn;
    this.axConfigPath = axConfigPath;
    this.supervisorConfigPath = path.join(homeDir, "supervisor-config.json");
    this.store = new SupervisorCaseStore(homeDir);
    this.launchFn = launchFn;
    this.launchManagerFn = launchManagerFn;
    this.notifyFn = notifyFn;
    this._externalIsLaunchBusyFn = isLaunchBusyFn;
    this._externalSetLaunchBusyFn = setLaunchBusyFn;
    this._localLaunchBusy = false;
    this.isLaunchBusyFn = () => Boolean(this._localLaunchBusy || this._externalIsLaunchBusyFn());
    this.setLaunchBusyFn = (busy) => {
      this._localLaunchBusy = Boolean(busy);
      this._externalSetLaunchBusyFn(Boolean(busy));
    };
    this.fetchFn = fetchFn;
    this.listBoardsFn = listBoardsFn || (() => {
      const global = listSwarms().map((swarm) => ({ swarm, project: null, label: `${swarm} (global)` }));
      const projects = listProjects().map((p) => ({
        swarm: p.swarm,
        project: p.root,
        label: `${path.basename(p.root)}${p.swarm === "default" ? "" : ` / ${p.swarm}`}`,
      }));
      return [...projects, ...global];
    });
    this.openStoreFn = openStoreFn || (async (swarm, project) => followMove(new SwarmStore(swarm, { project: project || null })));
    this.config = loadSupervisorConfig({ axConfigPath: this.axConfigPath, supervisorConfigPath: this.supervisorConfigPath });
    this.bridge = bridgeClient || new AxBridgeClient({
      baseUrl: this.config.bridgeUrl,
      tokenPath: path.join(homeDir, "ax-bridge.token"),
      fetchFn,
    });

    this.timer = null;
    this.leaseTimer = null;
    this.inFlight = false;
    this._activeOpPromise = null;
    this.stoppedFirstSeen = new Map();
    this.missingStreaks = new Map();
    this.deepScrollCooldowns = new Map();
    this.boardCooldowns = new Map();
    this.lastScanAt = null;
    this.lastError = null;
    this.lastBridgeHealth = { ok: false, authorized: false, error: "not_checked" };
    this.lastLiveGeminiInstances = [];
    this.lastSidebarEntries = [];
    this.lastDefaultSidebarPid = null;
    this.lastDefaultSidebarPartial = false;
    this.lastSidebarByPid = new Map();
    this.lastSidebarAt = 0;
    this.lastSlots = { globalActive: 0, maxGlobal: this.config.maxGlobalWorkers, perBoard: {} };
    this.lastBoardStates = [];
    this.lastConflicts = [];
    this.foregroundBlockedSince = 0;
    this.foregroundBlockedNotifiedAt = 0;
    this.skipStats = { lastReason: null, lastAt: null, counts: {} };
    this._finishedBoardCache = new Map();
  }

  _noteSkip(reason) {
    this.skipStats.lastReason = reason;
    this.skipStats.lastAt = new Date().toISOString();
    this.skipStats.counts[reason] = (this.skipStats.counts[reason] || 0) + 1;
  }

  _noteForegroundBlocked(idleSeconds) {
    const nowMs = Date.now();
    if (!this.foregroundBlockedSince) this.foregroundBlockedSince = nowMs;
    this._noteSkip("foreground_launch_wait_user_idle");
    // Surface (once per 10 min) when foreground launches have been blocked by continuous user activity for > 3 min,
    // so "nothing is happening" is never silent.
    if (nowMs - this.foregroundBlockedSince > 180_000 && nowMs - this.foregroundBlockedNotifiedAt > 600_000) {
      this.foregroundBlockedNotifiedAt = nowMs;
      this.store.appendTimeline({
        kind: "wait_user_idle",
        summary: `已连续 ${Math.round((nowMs - this.foregroundBlockedSince) / 60_000)} 分钟检测到你在操作电脑，开新窗/唤醒 Manager 需要约 ${this.config.idleBeforeLaunchSec} 秒无键鼠空闲（后台续跑与催单不受影响）`,
      });
      this.notifyFn("AI Supervisor · 等待空闲开窗", `需要约 ${this.config.idleBeforeLaunchSec} 秒不动键鼠来拉起新窗口（当前空闲 ${Math.round(idleSeconds)} 秒）。`);
    }
  }

  _pruneTrackingMaps(loadedBoards, nowMs) {
    const activeTrackKeys = new Set();
    const activeBoardKeys = new Set();
    for (const { state } of loadedBoards || []) {
      if (!state || state.finishedAt) continue;
      const bKey = boardKey(state.project || null, state.swarm || "default");
      activeBoardKeys.add(bKey);
      for (const task of state.tasks || []) {
        if (task.status === "in_progress" && task.assignee) {
          activeTrackKeys.add(`${bKey}#${task.id}@${String(task.assignee).toLowerCase()}`);
        }
      }
    }
    for (const k of this.stoppedFirstSeen.keys()) {
      if (!activeTrackKeys.has(k)) this.stoppedFirstSeen.delete(k);
    }
    for (const k of this.missingStreaks.keys()) {
      if (!activeTrackKeys.has(k)) this.missingStreaks.delete(k);
    }
    for (const k of this.deepScrollCooldowns.keys()) {
      if (!activeTrackKeys.has(k)) this.deepScrollCooldowns.delete(k);
    }
    for (const [k, until] of this.boardCooldowns.entries()) {
      if (!activeBoardKeys.has(k) || (typeof until === "number" && until <= nowMs)) {
        this.boardCooldowns.delete(k);
      }
    }
    // Hard safety cap against unbounded growth
    for (const m of [this.stoppedFirstSeen, this.missingStreaks, this.boardCooldowns]) {
      while (m.size > MAX_TRACKING_MAP_ENTRIES) {
        const oldest = m.keys().next().value;
        if (oldest === undefined) break;
        m.delete(oldest);
      }
    }
  }

  async _withExclusiveLock(fn) {
    while (this.inFlight && this._activeOpPromise) {
      try {
        await this._activeOpPromise;
      } catch {}
    }
    this.inFlight = true;
    let resolveDone;
    this._activeOpPromise = new Promise((r) => {
      resolveDone = r;
    });
    try {
      return await fn();
    } finally {
      this.inFlight = false;
      this._activeOpPromise = null;
      resolveDone();
    }
  }

  resolveBoardBridgeContext(ops, fallbackSidebar = this.lastSidebarEntries, sidebarByPid = this.lastSidebarByPid) {
    const spec = resolveTargetGeminiSpec(ops?.targetGemini, this.lastLiveGeminiInstances || []);
    const map = sidebarByPid instanceof Map ? sidebarByPid : this.lastSidebarByPid;
    if (!spec.bound) {
      if (map && map.size > 0) {
        const pooledEntries = [];
        const allTargetPids = [];
        let anyPartial = false;
        for (const [pid, item] of map.entries()) {
          allTargetPids.push(pid);
          if (item?.partial) anyPartial = true;
          for (const e of (item?.entries || [])) {
            pooledEntries.push(e && typeof e === "object" && e._geminiPid == null ? { ...e, _geminiPid: pid } : e);
          }
        }
        return {
          targetPid: null,
          targetBundleId: null,
          targetAppPath: null,
          bound: false,
          missing: false,
          allTargetPids,
          sidebarEntries: pooledEntries.length > 0 ? pooledEntries : (Array.isArray(fallbackSidebar) ? fallbackSidebar : []),
          sidebarPartial: anyPartial || Boolean(this.lastDefaultSidebarPartial),
        };
      }
      return {
        targetPid: null,
        targetBundleId: null,
        targetAppPath: null,
        bound: false,
        missing: false,
        allTargetPids: this.lastDefaultSidebarPid ? [this.lastDefaultSidebarPid] : [],
        sidebarEntries: Array.isArray(fallbackSidebar) ? fallbackSidebar : [],
        sidebarPartial: Boolean(this.lastDefaultSidebarPartial),
      };
    }
    if (spec.missing) {
      return {
        targetPid: spec.targetPid || null,
        targetBundleId: spec.targetBundleId || null,
        targetAppPath: spec.targetAppPath || null,
        bound: true,
        missing: true,
        allTargetPids: spec.targetPid ? [spec.targetPid] : [],
        sidebarEntries: [],
        sidebarPartial: false,
      };
    }
    const hit = map?.get(spec.targetPid);
    return {
      targetPid: spec.targetPid,
      targetBundleId: spec.targetBundleId || null,
      targetAppPath: spec.targetAppPath || null,
      bound: true,
      missing: false,
      allTargetPids: spec.targetPid ? [spec.targetPid] : [],
      sidebarEntries: hit ? hit.entries : (Array.isArray(fallbackSidebar) ? fallbackSidebar : []),
      sidebarPartial: hit ? Boolean(hit.partial) : Boolean(this.lastDefaultSidebarPartial),
    };
  }

  getBoardRuntimeStatus(project, swarm, state, nowMs = Date.now()) {
    const ops = this.store.readBoardOps(project || null, swarm || "default");
    const boardBridge = this.resolveBoardBridgeContext(ops);
    const sidebarFresh = !boardBridge.missing
      && Array.isArray(boardBridge.sidebarEntries)
      && this.lastSidebarAt > 0
      && nowMs - this.lastSidebarAt < 60_000
      && Boolean(this.lastBridgeHealth?.ok && this.lastBridgeHealth?.authorized);
    return boardPolicy.classifyBoardInProgressTasks(state, {
      sidebarEntries: sidebarFresh ? boardBridge.sidebarEntries : [],
      sidebarFresh,
      ops,
      nowMs,
    });
  }

  getBoardLiveAgents(project, swarm, state, nowMs = Date.now()) {
    const ops = this.store.readBoardOps(project || null, swarm || "default");
    const boardBridge = this.resolveBoardBridgeContext(ops);
    const sidebarFresh = !boardBridge.missing
      && Array.isArray(boardBridge.sidebarEntries)
      && this.lastSidebarAt > 0
      && nowMs - this.lastSidebarAt < 60_000
      && Boolean(this.lastBridgeHealth?.ok && this.lastBridgeHealth?.authorized);
    const streamingAgents = new Set();
    if (!sidebarFresh || !state?.agents) return { sidebarFresh, streamingAgents };
    const convMap = ops?.conversationIdByAgent || {};
    const genericNames = new Set(["manager", "worker", "reviewer", "agent", "assistant"]);
    for (const name of Object.keys(state.agents)) {
      const mappedId = convMap?.[name] || convMap?.[name.toLowerCase()];
      if (genericNames.has(name.toLowerCase()) && !mappedId) continue;
      const { entry } = matchSidebarForAssignee(boardBridge.sidebarEntries, name, convMap);
      if (entry?.is_in_progress) streamingAgents.add(name);
    }
    return { sidebarFresh, streamingAgents };
  }

  reloadConfig() {
    const prevPollMs = this.config?.pollIntervalMs;
    this.config = loadSupervisorConfig({ axConfigPath: this.axConfigPath, supervisorConfigPath: this.supervisorConfigPath });
    this.bridge.baseUrl = this.config.bridgeUrl;
    if (this.timer && prevPollMs && this.config.pollIntervalMs !== prevPollMs) {
      clearInterval(this.timer);
      this.timer = setInterval(() => {
        this.runCycle({ force: false }).catch(() => {});
      }, this.config.pollIntervalMs);
      this.timer.unref();
    }
    return this.config;
  }

  isBoardManaged(project, swarm) {
    const key = boardKey(project, swarm);
    return !(this.config.ignoredBoards || []).includes(key);
  }

  setBoardManaged(project, swarm, managed) {
    this.reloadConfig();
    const key = boardKey(project, swarm);
    const set = new Set(this.config.ignoredBoards || []);
    if (managed) set.delete(key);
    else set.add(key);
    saveSupervisorOverride({ ignoredBoards: [...set] }, this.supervisorConfigPath);
    this.reloadConfig();
    this.store.appendTimeline({
      kind: "control",
      swarm: swarm || "",
      summary: managed ? `看板「${swarm}」已切回「🤖 自动调度」` : `看板「${swarm}」已设为「👁 仅观测」（Supervisor 不再自动干预）`,
    });
    for (const b of this.lastBoardStates) {
      if (boardKey(b.project, b.swarm) === key) {
        b.managed = Boolean(managed);
      }
    }
    return this.getState();
  }

  start() {
    if (this.timer) return;
    this.reloadConfig();
    if (this.config.enabled) {
      try {
        this.store.writeLease(true);
      } catch {}
    }
    // Independent 10s lease heartbeat so slow 30s LLM calls NEVER expire the failover lease
    this.leaseTimer = setInterval(() => {
      try {
        this.store.writeLease(Boolean(this.config.enabled));
      } catch {}
    }, 10_000);
    this.leaseTimer.unref();

    this.runCycle({ force: false }).catch(() => {});
    this.timer = setInterval(() => {
      this.runCycle({ force: false }).catch(() => {});
    }, this.config.pollIntervalMs);
    this.timer.unref();
  }

  stop() {
    if (this.timer) {
      clearInterval(this.timer);
      this.timer = null;
    }
    if (this.leaseTimer) {
      clearInterval(this.leaseTimer);
      this.leaseTimer = null;
    }
    try {
      this.store.writeLease(false);
    } catch {}
  }

  setEnabled(enabled) {
    saveSupervisorOverride({ enabled: Boolean(enabled) }, this.supervisorConfigPath);
    this.reloadConfig();
    if (!this.config.enabled) {
      this.store.writeLease(false);
      this.store.appendTimeline({ kind: "control", summary: "AI Supervisor 已手动暂停（GeminiAXBridge 自动接回兜底）" });
    } else {
      this.store.appendTimeline({ kind: "control", summary: "AI Supervisor 已恢复调度" });
      this.runCycle({ force: false }).catch(() => {});
    }
    return this.getState();
  }

  async triggerScanNow() {
    return this.runCycle({ force: true });
  }

  dismissCard(cardId) {
    const ok = this.store.dismissCard(cardId);
    if (ok) this.store.appendTimeline({ kind: "card", summary: `已归档人工批示卡 ${cardId}` });
    return { ok, cards: this.store.readCards() };
  }

  // P1-11: Serialize executeCardAction against concurrent runCycle & double-clicks via _withExclusiveLock
  async executeCardAction(cardId, actionType) {
    return this._withExclusiveLock(async () => {
      const card = this.store.readCards().find((c) => c.id === cardId);
      if (!card) return { ok: false, error: "card_not_found" };

      if (actionType === "dismiss") {
        this.store.dismissCard(cardId);
        return { ok: true, message: "已忽略该提醒卡片" };
      }
      if (actionType === "reply_continue") {
        const ops = card.swarm ? this.store.readBoardOps(card.project || null, card.swarm || "default") : null;
        const boardBridge = ops ? this.resolveBoardBridgeContext(ops) : { targetPid: null, missing: false };
        if (boardBridge.missing) {
          return { ok: false, error: "target_gemini_not_running", message: "当前看板绑定的目标 Gemini 实例未运行。" };
        }
        const r = await this.bridge.sendReply({
          conversationId: card.conversationId,
          title: card.assignee,
          text: "请按当前方案继续完成剩余步骤并验证后提交 swarmctl done。",
          force: true,
          returnToPrevious: true,
          targetPid: boardBridge.targetPid,
        });
        if (r.ok) {
          this.store.dismissCard(cardId);
          if (card.taskId != null && card.swarm) {
            const prevCase = this.store.readTaskCase(card.project || null, card.swarm, card.taskId);
            this.store.appendTaskEvent(
              card.project || null,
              card.swarm,
              { id: card.taskId, title: card.title, assignee: card.assignee, status: "in_progress" },
              "human_reply_continue",
              "人工点击卡片发送继续指令",
              {
                consecutiveDeferCount: 0,
                lastActionAt: Date.now(),
                lastActionKind: "resume",
                resumeCount: (prevCase?.resumeCount || 0) + 1,
              },
            );
          }
          this.store.appendTimeline({ kind: "human_action", swarm: card.swarm, taskId: card.taskId, summary: `人工批示：向 ${card.assignee} 发送继续指令` });
        }
        return r;
      }
      if (actionType === "handover_new_window") {
        let richBrief = card.handoffBrief ? String(card.handoffBrief).trim() : "";
        if (!richBrief && card.taskId != null && card.swarm) {
          try {
            const stStore = await this.openStoreFn(card.swarm, card.project || null);
            const st = await stStore.view();
            const matchedTask = (st?.tasks || []).find((t) => t.id === card.taskId);
            if (matchedTask) {
              richBrief = buildHandoverFocusBrief({ task: matchedTask, reason: card.summary });
            }
          } catch {}
        }
        const res = await this._launchHandoverWorker({
          project: card.project,
          swarm: card.swarm,
          taskId: card.taskId,
          handoffBrief: richBrief || `接管原受阻/中毒任务 #${card.taskId || ""}：${card.summary}`,
          reason: "人工点击卡片触发换新窗接管",
          sidebarEntries: this.lastSidebarEntries || [],
          ignoreKeyboardGuard: true,
          canLaunchForeground: true,
        });
        if (res.ok) {
          if (card.taskId != null && card.swarm) {
            const prevCase = this.store.readTaskCase(card.project || null, card.swarm, card.taskId);
            this.store.appendTaskEvent(
              card.project || null,
              card.swarm,
              { id: card.taskId, title: prevCase?.title || card.title, assignee: res.workerName || card.assignee, status: "todo" },
              "human_handover",
              `人工点击卡片换新窗接管: ${res.workerName || "fresh-worker"}`,
              {
                handoverCount: (prevCase?.handoverCount || 0) + 1,
                consecutiveDeferCount: 0,
                lastActionAt: Date.now(),
                lastActionKind: "handover",
              },
            );
          }
          this.store.dismissCard(cardId);
        }
        return res;
      }
      if (actionType === "wake_manager") {
        const res = await this.wakeManagerForBoard(card.project, card.swarm, { force: true, customReason: "人工从批示卡唤醒收官 Manager" });
        if (res.ok) this.store.dismissCard(cardId);
        return res;
      }
      if (actionType === "reset_respawn_cap") {
        const ops = this.store.readBoardOps(card.project || null, card.swarm || "default");
        ops.respawnCount = 0;
        ops.lastRespawnAt = 0;
        this.store.writeBoardOps(card.project || null, card.swarm || "default", ops);
        this.store.dismissCard(cardId);
        this.store.appendTimeline({ kind: "control", swarm: card.swarm, summary: `人工重置「${card.swarm}」自动开窗上限计数` });
        return { ok: true, message: "已重置开窗计数，Supervisor 将在下轮继续接力" };
      }
      return { ok: false, error: `unknown_action:${actionType}` };
    });
  }

  getState() {
    const cfg = this.config;
    return {
      ok: true,
      enabled: cfg.enabled,
      inFlight: this.inFlight,
      lastScanAt: this.lastScanAt,
      lastError: this.lastError,
      bridge: {
        url: cfg.bridgeUrl,
        connected: Boolean(this.lastBridgeHealth?.ok),
        authorized: Boolean(this.lastBridgeHealth?.authorized),
        launcherLockActive: Boolean(this.lastBridgeHealth?.launcher_lock_active),
        externalSupervisorLeaseActive: Boolean(this.lastBridgeHealth?.external_supervisor_active),
        error: this.lastBridgeHealth?.ok ? null : this.lastBridgeHealth?.error || "unreachable",
      },
      config: {
        llmEnabled: cfg.llm.enabled,
        llmConfigured: cfg.llm.configured,
        llmModel: cfg.llm.model,
        llmHost: cfg.llm.host,
        maxGlobalWorkers: cfg.maxGlobalWorkers,
        maxPerBoardWorkers: cfg.maxPerBoardWorkers,
        maxManagerWakeupsPerBoard: cfg.maxManagerWakeupsPerBoard,
        managerIdleWaitSec: cfg.managerIdleWaitSec,
        managerWakeupCooldownSec: cfg.managerWakeupCooldownSec,
        pollIntervalMs: cfg.pollIntervalMs,
        ignoredBoards: cfg.ignoredBoards || [],
      },
      slots: this.lastSlots,
      conflicts: this.lastConflicts,
      boards: this.lastBoardStates,
      diagnostics: {
        lastSkipReason: this.skipStats.lastReason,
        lastSkipAt: this.skipStats.lastAt,
        skipCounts: this.skipStats.counts,
        foregroundBlockedSince: this.foregroundBlockedSince ? new Date(this.foregroundBlockedSince).toISOString() : null,
      },
      cards: this.store.readCards(),
      timeline: this.store.readTimeline().slice(0, 30),
    };
  }

  async wakeManagerForBoard(project, swarm, options = {}) {
    return wakeManagerForBoardImpl(this, project, swarm, options);
  }

  async synthesizeCloseoutBriefing(state, reason) {
    return synthesizeCloseoutBriefingImpl(this, state, reason);
  }

  async decideInterruptedTask({ state, task, chatSnap, caseFile, loadedBoards = [] }) {
    return decideInterruptedTaskImpl({
      llmCfg: this.config.llm,
      fetchFn: this.fetchFn,
      state,
      task,
      chatSnap,
      caseFile,
      loadedBoards,
      maxResumes: this.config.maxResumesPerTask,
    });
  }

  async _releaseTaskForHandover(store, taskId, reason, options = {}) {
    return releaseTaskForHandover(store, taskId, reason, options);
  }

  async _launchHandoverWorker(opts) {
    return launchHandoverWorker(this, opts);
  }

  async runCycle({ force = false } = {}) {
    if (this.inFlight) return { ok: true, skipped: "in_flight" };
    this.inFlight = true;
    let resolveDone;
    this._activeOpPromise = new Promise((r) => {
      resolveDone = r;
    });
    this.lastError = null;
    try {
      this.reloadConfig();
      const nowMs = Date.now();
      this.lastScanAt = new Date(nowMs).toISOString();

      const health = await this.bridge.health();
      this.lastBridgeHealth = health;
      const bridgeReady = Boolean(health?.ok && health?.authorized);
      this.lastLiveGeminiInstances = bridgeReady ? normalizeBridgeAttachedInstances(health) : [];

      if (!this.config.enabled) {
        this.store.writeLease(false);
        this.lastSidebarByPid = new Map();
        await this._refreshBoardSummariesOnly([]);
        return { ok: true, skipped: "disabled" };
      }

      // Keep lease active whenever Supervisor is enabled so restarting GeminiAXBridge never races into double-spawning
      this.store.writeLease(true);

      let sidebarEntries = [];
      let sidebarOk = false;
      let sidebarPartial = false;
      let sidebarErr = null;
      let userInteracting = false;
      let keyboardActive = false;
      let idleSeconds = 999;
      const sidebarByPid = new Map();
      let defaultSidebarPid = null;
      if (bridgeReady) {
        const sb = await this.bridge.listSidebar({ allowScroll: false });
        if (sb?.ok && Array.isArray(sb.entries)) {
          sidebarOk = true;
          sidebarPartial = Boolean(sb.sidebar_partial);
          sidebarEntries = sb.entries;
          defaultSidebarPid = Number(sb.gemini_pid) || this.lastLiveGeminiInstances[0]?.pid || null;
          if (defaultSidebarPid) {
            sidebarByPid.set(defaultSidebarPid, { entries: sb.entries, partial: sidebarPartial });
          }
          this.lastSidebarEntries = sb.entries;
          this.lastDefaultSidebarPid = defaultSidebarPid;
          this.lastDefaultSidebarPartial = sidebarPartial;
          this.lastSidebarAt = Date.now();
          userInteracting = Boolean(sb.user_interacting);
          keyboardActive = Boolean(sb.keyboard_active);
          idleSeconds = Number(sb.idle_seconds ?? 999);
        } else {
          sidebarErr = sb?.error || "sidebar_read_failed";
        }
      }

      // Load all boards (skip lock/JSON re-read for unchanged historical finishedAt boards)
      const boardList = this.listBoardsFn();
      const loadedBoards = [];
      for (const b of boardList) {
        try {
          const boardFile = b.project
            ? path.join(b.project, ".swarm", `${b.swarm}.json`)
            : path.join(this.homeDir, `${b.swarm}.json`);
          let fileMtimeMs = 0;
          try {
            fileMtimeMs = fs.statSync(boardFile).mtimeMs;
          } catch {}
          const finHit = fileMtimeMs > 0 ? this._finishedBoardCache.get(boardFile) : null;
          if (finHit && finHit.mtimeMs === fileMtimeMs) {
            loadedBoards.push({ meta: b, store: finHit.store, state: finHit.state, ops: finHit.ops });
            continue;
          }
          const store = await this.openStoreFn(b.swarm, b.project);
          const state = await store.view();
          const ops = this.store.readBoardOps(state.project || b.project || null, state.swarm || b.swarm || "default");
          if (state?.finishedAt && fileMtimeMs > 0) {
            if (this._finishedBoardCache.size > 256) this._finishedBoardCache.clear();
            this._finishedBoardCache.set(boardFile, { mtimeMs: fileMtimeMs, store, state, ops });
          } else {
            this._finishedBoardCache.delete(boardFile);
          }
          loadedBoards.push({ meta: b, store, state, ops });
        } catch {
          // skip transient unreadable board
        }
      }

      // Fetch sidebars for ALL live Gemini instances (so unbound boards never miss workers in background Gemini apps)
      // plus any additional explicitly bound Gemini instances referenced by active managed boards.
      if (bridgeReady && sidebarOk) {
        const wantedPids = new Set();
        for (const inst of this.lastLiveGeminiInstances) {
          if (inst?.pid && !sidebarByPid.has(inst.pid)) wantedPids.add(inst.pid);
        }
        for (const { state, ops } of loadedBoards) {
          if (!state || state.finishedAt || !ops?.targetGemini) continue;
          const proj = state.project || null;
          const sw = state.swarm || "default";
          if (!this.isBoardManaged(proj, sw)) continue;
          const spec = resolveTargetGeminiSpec(ops.targetGemini, this.lastLiveGeminiInstances);
          if (!spec.missing && spec.targetPid && !sidebarByPid.has(spec.targetPid)) {
            wantedPids.add(spec.targetPid);
          }
        }
        for (const pid of wantedPids) {
          const extraSb = await this.bridge.listSidebar({ allowScroll: false, targetPid: pid });
          if (extraSb?.ok && Array.isArray(extraSb.entries)) {
            sidebarByPid.set(pid, {
              entries: extraSb.entries,
              partial: Boolean(extraSb.sidebar_partial),
            });
          }
        }
      }
      this.lastSidebarByPid = sidebarByPid;

      // Prune tracking Maps when tasks leave in_progress so memory stays bounded
      this._pruneTrackingMaps(loadedBoards, nowMs);

      // Compute cross-board file lock conflicts across all active boards sharing the same project
      const allConflicts = [];
      const seenConflictProjects = new Set();
      for (const { state } of loadedBoards) {
        if (!state || state.finishedAt || !state.project) continue;
        const pNorm = path.resolve(String(state.project));
        if (seenConflictProjects.has(pNorm)) continue;
        seenConflictProjects.add(pNorm);
        const info = boardPolicy.collectProjectLocks(loadedBoards, state.project, state.swarm || "default", "");
        for (const c of info.conflicts) {
          allConflicts.push({ project: state.project, ...c });
        }
      }
      this.lastConflicts = allConflicts.slice(0, 12);

      // Auto-prune stale decision cards whose task is no longer in_progress or whose board finished
      this._pruneStaleCards(loadedBoards, sidebarOk ? sidebarEntries : null, sidebarByPid);

      // P0-6: Compute accurate global & per-board concurrency slots ONLY counting managed, non-temp, non-stale boards
      const sidebarStreamingCount = sidebarByPid.size > 0
        ? [...sidebarByPid.values()].reduce((acc, item) => acc + item.entries.filter((e) => e.is_in_progress).length, 0)
        : sidebarEntries.filter((e) => e.is_in_progress).length;
      const maxBoardAgeHours = Number(this.config.maxBoardAgeHours ?? 6);
      let managedBoardInProgressTotal = 0;
      const perBoardActive = {};
      const perBoardPending = {};
      for (const { state, ops } of loadedBoards) {
        if (state.finishedAt) continue;
        const proj = state.project || null;
        const sw = state.swarm || "default";
        const bKey = boardKey(proj, sw);
        const inProgCount = (state.tasks || []).filter((t) => t.status === "in_progress").length;
        const bCtx = this.resolveBoardBridgeContext(ops, sidebarEntries, sidebarByPid);
        const workerPending = boardPolicy.inspectBoardPendingWorkers(
          ops,
          state,
          sidebarOk && !bCtx.missing ? bCtx.sidebarEntries : null,
          nowMs,
          { ttlMs: 120_000, sidebarPartial: bCtx.sidebarPartial },
        ).count;
        perBoardActive[bKey] = inProgCount + workerPending;
        perBoardPending[bKey] = workerPending;

        if (!this.isBoardManaged(proj, sw)) continue;
        if (this.ignoreTempProjects && boardPolicy.isTempOrDemoProject(proj)) continue;
        const lastAct = boardPolicy.lastBoardActivityMs(state);
        if (maxBoardAgeHours > 0 && lastAct > 0 && nowMs - lastAct > maxBoardAgeHours * 3600_000) continue;
        managedBoardInProgressTotal += inProgCount + workerPending;
      }

      let boardInProgressTotal = managedBoardInProgressTotal;
      if (typeof boardPolicy.countGlobalActiveWorkers === "function") {
        const counted = boardPolicy.countGlobalActiveWorkers(loadedBoards, {
          isManagedFn: (p, s) => this.isBoardManaged(p, s),
          readBoardOpsFn: (p, s) => this.store.readBoardOps(p, s),
          sidebarEntriesForBoardFn: (_p, _s, bOps) => {
            if (!sidebarOk) return null;
            const bCtx = this.resolveBoardBridgeContext(bOps, sidebarEntries, sidebarByPid);
            return bCtx.missing ? [] : { entries: bCtx.sidebarEntries, partial: bCtx.sidebarPartial };
          },
          nowMs,
          maxBoardAgeHours,
          ignoreTempProjects: this.ignoreTempProjects,
        });
        if (typeof counted === "number" && Number.isFinite(counted)) {
          boardInProgressTotal = counted;
        } else if (counted && typeof counted === "object") {
          const val = Number(counted.globalActive ?? counted.total ?? counted.active);
          if (Number.isFinite(val)) boardInProgressTotal = val;
        }
      }

      const globalActive = Math.max(sidebarStreamingCount, boardInProgressTotal);
      this.lastSlots = {
        sidebarStreaming: sidebarStreamingCount,
        boardInProgress: boardInProgressTotal,
        globalActive,
        maxGlobal: this.config.maxGlobalWorkers,
        perBoard: perBoardActive,
      };

      // Refresh per-board dashboard summary (always runs, even if AX bridge is unauthorized)
      this._buildBoardSummaries(loadedBoards, sidebarEntries, nowMs);

      // Fail-closed: NEVER proceed with empty sidebarEntries if bridge is down or /sidebar timed out!
      if (!bridgeReady) {
        return { ok: true, skipped: "bridge_not_ready", bridge: health };
      }
      if (!sidebarOk) {
        this.lastError = sidebarErr;
        return { ok: true, skipped: "sidebar_unavailable", error: sidebarErr };
      }
      if (health.launcher_lock_active || this.isLaunchBusyFn()) {
        return { ok: true, skipped: "launcher_busy" };
      }
      if (!force && (userInteracting || keyboardActive)) {
        const reason = keyboardActive ? "user_keyboard_active" : "user_interacting_gemini";
        this._noteSkip(reason);
        return { ok: true, skipped: keyboardActive ? "user_keyboard_active" : "user_active" };
      }

      // Background AX inspect / reply never steals focus, so global keyboard activity in OTHER apps must not starve
      // the Supervisor. Only foreground window launching (which briefly activates Gemini) requires global idle time.
      const canLaunchForeground = force || (!userInteracting && idleSeconds >= this.config.idleBeforeLaunchSec);
      const maxUiActionsPerCycle = Math.max(1, Number(this.config.maxUiActionsPerCycle ?? 2));
      let uiActionsTaken = 0;
      let wantedForegroundLaunch = false;

      // ---- PHASE A: Interrupted / Stalled in_progress Tasks (0% -> 90%) ----
      const phaseA = await runRecoveryPhase(this, {
        loadedBoards,
        sidebarEntries,
        sidebarPartial,
        sidebarByPid,
        nowMs,
        force,
        canLaunchForeground,
        globalActive,
      });
      if (phaseA.earlyReturn) return phaseA.earlyReturn;
      uiActionsTaken += phaseA.uiActionsTaken || (phaseA.acted ? 1 : 0);
      if (phaseA.wantedForegroundLaunch) wantedForegroundLaunch = true;

      // ---- PHASE B: Wave Relay (P1-3: pure-store maintenance runs even when canLaunchForeground === false) ----
      const phaseB = await runWaveRelayPhase(this, {
        loadedBoards,
        sidebarEntries,
        sidebarByPid,
        perBoardActive,
        perBoardPending,
        nowMs,
        force,
        canLaunchForeground,
        globalActive,
        maxUiActionsRemaining: Math.max(0, maxUiActionsPerCycle - uiActionsTaken),
      });
      uiActionsTaken += phaseB.uiActionsTaken || (phaseB.acted ? 1 : 0);
      if (phaseB.wantedForegroundLaunch) wantedForegroundLaunch = true;

      // ---- PHASE C: 90% -> 100% Manager / Reviewer Closeout Auto-Wakeup ----
      if (globalActive < this.config.maxGlobalWorkers) {
        const phaseC = await runCloseoutPhase(this, {
          loadedBoards,
          sidebarEntries,
          sidebarByPid,
          nowMs,
          force,
          canLaunchForeground,
          maxUiActionsRemaining: Math.max(0, maxUiActionsPerCycle - uiActionsTaken),
        });
        uiActionsTaken += phaseC.uiActionsTaken || (phaseC.acted ? 1 : 0);
        if (phaseC.wantedForegroundLaunch) wantedForegroundLaunch = true;
      }

      // P1-6: Only record foreground-blocked / wait_user_idle when at least one phase ACTUALLY wanted a foreground launch!
      if (!canLaunchForeground && wantedForegroundLaunch) {
        this._noteForegroundBlocked(idleSeconds);
      } else {
        this.foregroundBlockedSince = 0;
      }

      const acted = uiActionsTaken > 0;
      this._buildBoardSummaries(loadedBoards, sidebarEntries, nowMs, sidebarByPid);
      return { ok: true, acted, uiActionsTaken, globalActive };
    } catch (err) {
      this.lastError = err?.message || String(err);
      return { ok: false, error: this.lastError };
    } finally {
      this.inFlight = false;
      this._activeOpPromise = null;
      resolveDone();
    }
  }

  _pruneStaleCards(loadedBoards, sidebarEntries, sidebarByPid = this.lastSidebarByPid) {
    const cards = this.store.readCards();
    if (!cards.length) return;
    const byBoard = new Map();
    for (const { state } of loadedBoards) {
      byBoard.set(boardKey(state.project, state.swarm), state);
    }
    const kept = cards.filter((c) => {
      if (!c.swarm) return true;
      const st = byBoard.get(boardKey(c.project, c.swarm));
      if (!st) return true;
      if (st.finishedAt) return false;
      if (c.taskId != null) {
        const task = (st.tasks || []).find((t) => t.id === c.taskId);
        const keyStr = String(c.dedupKey || "");
        if (keyStr.startsWith("handover_queued:")) {
          if (!task || task.status !== "todo" || Boolean(task.assignee)) return false;
        } else {
          if (!task || task.status !== "in_progress") return false;
          // If another fresh worker has already taken over this task, auto-clear the old assignee's stale card!
          if (c.assignee && task.assignee && String(task.assignee).toLowerCase() !== String(c.assignee).toLowerCase()) {
            return false;
          }
        }
      }
      if (sidebarEntries && c.assignee) {
        const keyStr = String(c.dedupKey || "");
        if (keyStr.startsWith("missing:") || keyStr.startsWith("inspect_failed:")) {
          const ops = this.store.readBoardOps(c.project || null, c.swarm);
          const boardBridge = this.resolveBoardBridgeContext(ops, sidebarEntries, sidebarByPid);
          if (!boardBridge.missing) {
            const { entry } = matchSidebarForAssignee(boardBridge.sidebarEntries, c.assignee, ops.conversationIdByAgent);
            if (keyStr.startsWith("missing:") && entry) return false;
            if (keyStr.startsWith("inspect_failed:") && (entry?.is_in_progress || entry?.is_flagged)) return false;
          }
        }
      }
      return true;
    });
    if (kept.length !== cards.length) {
      this.store.writeCards(kept);
    }
  }

  async _refreshBoardSummariesOnly(sidebarEntries) {
    const loadedBoards = [];
    for (const b of this.listBoardsFn()) {
      try {
        const store = await this.openStoreFn(b.swarm, b.project);
        const state = await store.view();
        loadedBoards.push({ meta: b, store, state });
      } catch {}
    }
    this._buildBoardSummaries(loadedBoards, sidebarEntries, Date.now(), this.lastSidebarByPid);
  }

  _buildBoardSummaries(loadedBoards, sidebarEntries, nowMs, sidebarByPid = this.lastSidebarByPid) {
    this.lastBoardStates = loadedBoards.map(({ meta, state }) => {
      const proj = state.project || meta.project || null;
      const sw = state.swarm || meta.swarm;
      const live = (state.tasks || []).filter((t) => t.status !== "cancelled");
      const done = live.filter((t) => t.status === "done").length;
      const inProgress = live.filter((t) => t.status === "in_progress").length;
      const review = live.filter((t) => t.status === "review").length;
      const blocked = live.filter((t) => t.status === "blocked").length;
      const runnable = boardPolicy.countWorkerRunnable(state);
      const ops = this.store.readBoardOps(proj, sw);
      const managed = this.isBoardManaged(proj, sw);
      const boardBridge = this.resolveBoardBridgeContext(ops, sidebarEntries, sidebarByPid);
      const effSidebar = boardBridge.missing ? [] : boardBridge.sidebarEntries;
      const sidebarFresh = !boardBridge.missing && Array.isArray(effSidebar) && effSidebar.length > 0 && Boolean(this.lastBridgeHealth?.ok && this.lastBridgeHealth?.authorized);
      const runtime = boardPolicy.classifyBoardInProgressTasks(state, { sidebarEntries: effSidebar, sidebarFresh, ops, nowMs });
      const projectBoards = loadedBoards
        .map((b) => b.state)
        .filter((s) => s && (s.project || null) === proj)
        .map((s) => ({ swarm: s.swarm || "default", finished: Boolean(s.finishedAt) }));
      const closeout = boardPolicy.evaluateCloseoutReadiness(state, {
        sidebarEntries: effSidebar,
        ops,
        nowMs,
        projectBoards,
        managerIdleWaitSec: this.config.managerIdleWaitSec,
        managerWakeupCooldownSec: this.config.managerWakeupCooldownSec,
        maxManagerWakeupsPerBoard: this.config.maxManagerWakeupsPerBoard,
        ignoreTempProjects: this.ignoreTempProjects,
      });
      const isoPolicy = isolationPolicy(state);
      return {
        swarm: sw,
        project: proj,
        label: meta.label || sw,
        managed,
        isolationMode: isoPolicy.mode,
        isolationSource: isoPolicy.source,
        finished: Boolean(state.finishedAt),
        percent: live.length ? Math.round((done / live.length) * 100) : 0,
        done,
        total: live.length,
        inProgress,
        activeRunning: runtime.activeRunning,
        stalledInProgress: runtime.stalledInProgress,
        review,
        blocked,
        runnable,
        managerWakeups: ops.managerWakeups || 0,
        maxManagerWakeups: this.config.maxManagerWakeupsPerBoard,
        closeoutStatus: !managed ? "unmanaged" : closeout.ready ? "ready" : closeout.reason,
        closeoutReason: closeout.triggerReason || "",
      };
    });
  }
}
