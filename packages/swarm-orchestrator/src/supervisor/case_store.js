// Rolling Case File & Board Ops Ledger (Strictly under ~/.swarm-mcp/, NEVER in git repo)

import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { normalizeTargetGemini } from "../launcher.js";
import { swarmHome } from "../store.js";
import { MAX_CASE_BYTES } from "./constants.js";

export function atomicWriteJson(filePath, data) {
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  const tmp = `${filePath}.${process.pid}.${Date.now()}.${Math.random().toString(16).slice(2, 8)}.tmp`;
  try {
    fs.writeFileSync(tmp, JSON.stringify(data, null, 2), "utf8");
    fs.renameSync(tmp, filePath);
  } catch (err) {
    try {
      fs.unlinkSync(tmp);
    } catch {}
    throw err;
  }
}

export function readJsonSafe(filePath, fallback = null) {
  try {
    return JSON.parse(fs.readFileSync(filePath, "utf8"));
  } catch {
    return fallback;
  }
}

export function sanitizeKey(raw) {
  const s = String(raw || "default")
    .trim()
    .replace(/[^a-zA-Z0-9\u4e00-\u9fff._-]+/g, "_")
    .replace(/^_+|_+$/g, "");
  return (s || "default").slice(0, 96);
}

export function boardKey(project, swarm) {
  const p = project ? path.basename(String(project)) : "global";
  return sanitizeKey(`${p}__${swarm || "default"}`);
}

export function compactCaseFile(caseObj) {
  const out = {
    taskId: Number(caseObj.taskId || 0),
    swarm: String(caseObj.swarm || "").slice(0, 80),
    project: String(caseObj.project || "").slice(0, 180),
    title: String(caseObj.title || "").slice(0, 140),
    assignee: String(caseObj.assignee || "").slice(0, 80),
    status: String(caseObj.status || "in_progress"),
    resumeCount: Number(caseObj.resumeCount || 0),
    callbackRecoveryCount: Number(caseObj.callbackRecoveryCount || 0),
    blockedRequeueCount: Number(caseObj.blockedRequeueCount || 0),
    handoverCount: Number(caseObj.handoverCount || 0),
    nudgeCount: Number(caseObj.nudgeCount || 0),
    inspectFailCount: Number(caseObj.inspectFailCount || 0),
    consecutiveDeferCount: Number(caseObj.consecutiveDeferCount || 0),
    lastActionAt: Number(caseObj.lastActionAt || 0),
    lastWorkActivityAt: Number(caseObj.lastWorkActivityAt || 0),
    lastActionKind: String(caseObj.lastActionKind || "").slice(0, 32),
    lastNudgeAt: Number(caseObj.lastNudgeAt || 0),
    lastChatSummary: String(caseObj.lastChatSummary || "").slice(0, 700),
    lastErrorBanner: String(caseObj.lastErrorBanner || "").slice(0, 160),
    poisonedConversations: Array.isArray(caseObj.poisonedConversations)
      ? [...new Set(caseObj.poisonedConversations.map((x) => String(x).slice(0, 80)))].slice(-8)
      : [],
    chronicle: Array.isArray(caseObj.chronicle)
      ? caseObj.chronicle.slice(-6).map((c) => ({
          at: String(c.at || new Date().toISOString()),
          kind: String(c.kind || "event").slice(0, 32),
          note: String(c.note || "").slice(0, 140),
        }))
      : [],
    escalatedCardId: caseObj.escalatedCardId ? String(caseObj.escalatedCardId) : null,
    updatedAt: new Date().toISOString(),
  };

  // Enforce strict < 2.5KB serialized budget
  let serialized = JSON.stringify(out);
  if (Buffer.byteLength(serialized, "utf8") > MAX_CASE_BYTES) {
    out.lastChatSummary = out.lastChatSummary.slice(0, 320);
    out.chronicle = out.chronicle.slice(-4).map((c) => ({ ...c, note: c.note.slice(0, 90) }));
    serialized = JSON.stringify(out);
  }
  if (Buffer.byteLength(serialized, "utf8") > MAX_CASE_BYTES) {
    out.lastChatSummary = out.lastChatSummary.slice(0, 140);
    out.chronicle = out.chronicle.slice(-3);
  }
  return out;
}

export class SupervisorCaseStore {
  constructor(homeDir = swarmHome()) {
    this.homeDir = homeDir;
    this.casesDir = path.join(homeDir, "cases");
    this.opsDir = path.join(homeDir, "ops");
    this.cardsFile = path.join(homeDir, "supervisor-cards.json");
    this.timelineFile = path.join(homeDir, "supervisor-timeline.json");
    this.leaseFile = path.join(homeDir, "supervisor-active.json");
  }

  taskCasePath(project, swarm, taskId) {
    return path.join(this.casesDir, boardKey(project, swarm), `task-${taskId}.json`);
  }

  boardOpsPath(project, swarm) {
    return path.join(this.opsDir, `${boardKey(project, swarm)}.json`);
  }

  readTaskCase(project, swarm, taskId) {
    return readJsonSafe(this.taskCasePath(project, swarm, taskId), null);
  }

  writeTaskCase(project, swarm, taskId, caseObj) {
    const compacted = compactCaseFile({ ...caseObj, project, swarm, taskId });
    atomicWriteJson(this.taskCasePath(project, swarm, taskId), compacted);
    return compacted;
  }

  appendTaskEvent(project, swarm, task, kind, note, extra = {}) {
    const existing = this.readTaskCase(project, swarm, task.id) || {
      taskId: task.id,
      swarm,
      project: project || "",
      title: task.title || `Task #${task.id}`,
      assignee: task.assignee || "",
      status: task.status || "in_progress",
      resumeCount: 0,
      handoverCount: 0,
      lastActionAt: 0,
      poisonedConversations: [],
      chronicle: [],
    };
    const next = {
      ...existing,
      ...extra,
      title: task.title || existing.title,
      assignee: task.assignee || existing.assignee,
      status: task.status || existing.status,
      chronicle: [
        ...(Array.isArray(existing.chronicle) ? existing.chronicle : []),
        { at: new Date().toISOString(), kind, note: String(note || "").slice(0, 140) },
      ].slice(-6),
    };
    return this.writeTaskCase(project, swarm, task.id, next);
  }

  readBoardOps(project, swarm) {
    const base = readJsonSafe(this.boardOpsPath(project, swarm), null) || {};
    const wakeFp = base.wakeFingerprint
      ? String(base.wakeFingerprint)
      : base.lastManagerWakeFingerprint
        ? String(base.lastManagerWakeFingerprint)
        : null;
    return {
      swarm,
      project: project || "",
      idleSince: base.idleSince ?? null,
      managerWakeups: Number(base.managerWakeups || 0),
      lastManagerWakeAt: Number(base.lastManagerWakeAt || 0),
      managerWakeFailCount: Number(base.managerWakeFailCount || 0),
      managerTransientDeferUntil: Number(base.managerTransientDeferUntil || 0),
      wakeFingerprint: wakeFp,
      lastManagerWakeFingerprint: wakeFp,
      managerNames: Array.isArray(base.managerNames) ? base.managerNames : [],
      respawnCount: Number(base.respawnCount || 0),
      lastRespawnAt: Number(base.lastRespawnAt || 0),
      spawnedNames: Array.isArray(base.spawnedNames) ? base.spawnedNames : [],
      poisonedConversations: Array.isArray(base.poisonedConversations) ? base.poisonedConversations : [],
      conversationIdByAgent: base.conversationIdByAgent && typeof base.conversationIdByAgent === "object" ? base.conversationIdByAgent : {},
      conversationBoundAtByAgent:
        base.conversationBoundAtByAgent && typeof base.conversationBoundAtByAgent === "object"
          ? base.conversationBoundAtByAgent
          : {},
      retiredConversationsByTask:
        base.retiredConversationsByTask && typeof base.retiredConversationsByTask === "object"
          ? base.retiredConversationsByTask
          : {},
      pendingLaunches: Array.isArray(base.pendingLaunches) ? base.pendingLaunches : [],
      completedNotifiedAt: base.completedNotifiedAt ?? null,
      managerCapEscalated: Boolean(base.managerCapEscalated),
      targetGemini: normalizeTargetGemini(base.targetGemini),
    };
  }

  writeBoardOps(project, swarm, ops) {
    const convEntries = Object.entries(ops.conversationIdByAgent || {}).slice(-50);
    const keptAgents = new Set(convEntries.map(([k]) => k));
    const boundAtEntries = Object.entries(ops.conversationBoundAtByAgent || {})
      .filter(([k, v]) => keptAgents.has(k) && typeof v === "number" && Number.isFinite(v) && v > 0)
      .slice(-50);
    const retiredRaw = ops.retiredConversationsByTask && typeof ops.retiredConversationsByTask === "object"
      ? Object.entries(ops.retiredConversationsByTask)
          .slice(-40)
          .map(([tid, list]) => [
            String(tid),
            [...new Set((Array.isArray(list) ? list : []).map((x) => String(x || "").trim()).filter(Boolean))].slice(-12),
          ])
          .filter(([, list]) => list.length > 0)
      : [];
    const nowMs = Date.now();
    const pending = (ops.pendingLaunches || [])
      .filter((p) => {
        if (!p?.name || typeof p.at !== "number") return false;
        if (p.failed === true || p.status === "failed" || p.status === "error") return false;
        return nowMs - p.at < 30 * 60_000;
      })
      .slice(-30);
    const wakeFp = ops.lastManagerWakeFingerprint ?? ops.wakeFingerprint ?? null;
    const cleaned = {
      ...ops,
      swarm,
      project: project || "",
      wakeFingerprint: wakeFp ? String(wakeFp) : null,
      lastManagerWakeFingerprint: wakeFp ? String(wakeFp) : null,
      managerNames: [...new Set((ops.managerNames || []).map((x) => String(x)))].slice(-30),
      spawnedNames: [...new Set((ops.spawnedNames || []).map((x) => String(x)))].slice(-40),
      poisonedConversations: [...new Set((ops.poisonedConversations || []).map((x) => String(x)))].slice(-40),
      conversationIdByAgent: Object.fromEntries(convEntries),
      conversationBoundAtByAgent: Object.fromEntries(boundAtEntries),
      retiredConversationsByTask: Object.fromEntries(retiredRaw),
      pendingLaunches: pending,
      targetGemini: normalizeTargetGemini(ops.targetGemini),
      updatedAt: new Date().toISOString(),
    };
    atomicWriteJson(this.boardOpsPath(project, swarm), cleaned);
    return cleaned;
  }

  writeCards(cards) {
    atomicWriteJson(this.cardsFile, (Array.isArray(cards) ? cards : []).slice(0, 12));
  }

  readCards() {
    const raw = readJsonSafe(this.cardsFile, []);
    return Array.isArray(raw) ? raw : [];
  }

  upsertCard(card) {
    const cards = this.readCards();
    const key = card.dedupKey || card.id;
    const existingIdx = cards.findIndex((c) => (c.dedupKey && c.dedupKey === key) || c.id === card.id);
    const full = {
      id: existingIdx >= 0 ? cards[existingIdx].id : card.id || `card-${crypto.randomBytes(4).toString("hex")}`,
      dedupKey: key,
      createdAt: existingIdx >= 0 ? cards[existingIdx].createdAt : new Date().toISOString(),
      updatedAt: new Date().toISOString(),
      severity: card.severity || "warn",
      swarm: card.swarm || "",
      project: card.project || null,
      taskId: card.taskId ?? null,
      assignee: card.assignee || "",
      conversationId: card.conversationId || "",
      title: String(card.title || "需要人工确认").slice(0, 100),
      summary: String(card.summary || "").slice(0, 360),
      recommendation: String(card.recommendation || "").slice(0, 180),
      ...(card.handoffBrief ? { handoffBrief: String(card.handoffBrief).slice(0, 1200) } : {}),
      ...(card.copyPrompt ? { copyPrompt: String(card.copyPrompt).slice(0, 8000) } : {}),
      actions: Array.isArray(card.actions) ? card.actions.slice(0, 4) : [],
    };
    const isNew = existingIdx < 0;
    if (existingIdx >= 0) cards[existingIdx] = full;
    else cards.unshift(full);
    atomicWriteJson(this.cardsFile, cards.slice(0, 12));
    return { card: full, isNew };
  }

  dismissCard(cardId) {
    const cards = this.readCards();
    const next = cards.filter((c) => c.id !== cardId);
    atomicWriteJson(this.cardsFile, next);
    return next.length !== cards.length;
  }

  clearCardsFor({ project = null, swarm, taskId = null } = {}) {
    const cards = this.readCards();
    if (!cards.length) return 0;
    const targetKey = boardKey(project, swarm);
    const next = cards.filter((c) => {
      if (boardKey(c.project, c.swarm) !== targetKey) return true;
      if (taskId != null) return c.taskId !== taskId;
      return false;
    });
    if (next.length !== cards.length) {
      atomicWriteJson(this.cardsFile, next);
    }
    return cards.length - next.length;
  }

  readTimeline() {
    const raw = readJsonSafe(this.timelineFile, []);
    return Array.isArray(raw) ? raw : [];
  }

  appendTimeline(entry) {
    const list = this.readTimeline();
    const item = {
      id: `ev-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 6)}`,
      at: new Date().toISOString(),
      kind: String(entry.kind || "info"),
      swarm: String(entry.swarm || ""),
      taskId: entry.taskId ?? null,
      actor: String(entry.actor || "supervisor"),
      summary: String(entry.summary || "").slice(0, 260),
    };
    list.unshift(item);
    atomicWriteJson(this.timelineFile, list.slice(0, 60));
    return item;
  }

  writeLease(enabled) {
    atomicWriteJson(this.leaseFile, {
      enabled: Boolean(enabled),
      pid: process.pid,
      at: Date.now(),
    });
  }
}
