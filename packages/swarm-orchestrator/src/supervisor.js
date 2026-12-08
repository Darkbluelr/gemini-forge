// Swarm AI Supervisor (0% -> 100% Unattended Operations & Continuity Coordinator)
//
// Decoupled hot-reloadable Node.js orchestration brain inside swarm-dashboard:
//   - Consumes the frozen macOS AX Bridge (127.0.0.1:56433, Bearer token in ~/.swarm-mcp/ax-bridge.token).
//   - Reuses the user's existing OpenAI-compatible Relay LLM config from GeminiAXBridge/config.json.
//   - Stores compact Rolling Task Case Files (< 2.5KB) strictly outside git under ~/.swarm-mcp/cases/ & ~/.swarm-mcp/ops/.
//   - Handles 0%->90% interrupted-task recovery, wave relay (respecting global & per-board caps),
//     90%->100% Manager/Reviewer closeout auto-wakeup (hard capped at 2x/board), blue-dot clearing,
//     and 3-line Human Decision Cards for real blockers/conflicts.

import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { SwarmStore, followMove, listProjects, listSwarms, pushEvent, swarmHome } from "./store.js";
import { isReviewRequired } from "./board.js";
import {
  launchDesktopWorkers,
  launchManagerCloseoutWindow,
  normalizeWorkerName,
} from "./launcher.js";
import {
  readRecentReservations,
  recordRecentReservations,
  swarmNamePrefix,
} from "./launch_cli.js";

export const DEFAULT_BRIDGE_URL = "http://127.0.0.1:56433";
function resolveDefaultAxConfigPath() {
  const candidates = [
    path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..", "ax-bridge", "config.json"),
    path.join(os.homedir(), "Projects", "gemini-forge", "packages", "ax-bridge", "config.json"),
    path.join(os.homedir(), ".swarm-mcp", "ax-bridge-config.json"),
  ];
  for (const c of candidates) {
    if (fs.existsSync(c)) return c;
  }
  return candidates[0];
}

export const DEFAULT_AX_CONFIG_PATH = resolveDefaultAxConfigPath();
export const MAX_CASE_BYTES = 2500;
export const MAX_REPLY_LEN = 500;

const DANGEROUS_REPLY_TOKENS = [
  "rm -rf",
  "rm -fr",
  "git reset --hard",
  "git push --force",
  "git push -f",
  "git clean -f",
  "git clean -fd",
  "git checkout --",
  "git restore ",
  "git stash",
  "sudo ",
  "mkfs",
  "dd if=",
  "shutdown",
  "reboot",
  "killall ",
];

function atomicWriteJson(filePath, data) {
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  const tmp = `${filePath}.tmp-${process.pid}-${Date.now()}`;
  fs.writeFileSync(tmp, JSON.stringify(data, null, 2), "utf8");
  fs.renameSync(tmp, filePath);
}

function readJsonSafe(filePath, fallback = null) {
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

export function resolveChatCompletionsUrl(rawBase) {
  let raw = String(rawBase || "").trim();
  while (raw.endsWith("/")) raw = raw.slice(0, -1);
  if (!raw) return null;
  if (!/^https?:\/\//i.test(raw)) raw = `https://${raw}`;
  const low = raw.toLowerCase();
  if (low.endsWith("/chat/completions")) return raw;
  if (low.endsWith("/v1") || low.endsWith("/v1beta/openai")) return `${raw}/chat/completions`;
  return `${raw}/v1/chat/completions`;
}

export function sanitizeReplyText(raw, fallback = "继续") {
  const clean = String(raw || "").trim();
  if (!clean) return { ok: false, text: fallback, reason: "empty_reply" };
  if (clean.length > MAX_REPLY_LEN) {
    return { ok: false, text: fallback, reason: "reply_too_long" };
  }
  const low = clean.toLowerCase();
  for (const tok of DANGEROUS_REPLY_TOKENS) {
    if (low.includes(tok)) {
      return { ok: false, text: fallback, reason: `destructive_token:${tok}` };
    }
  }
  return { ok: true, text: clean, reason: "ok" };
}

export function hardPreFilterChat({ lastAssistantReply = "", errorBanner = "", hardFilter = null } = {}) {
  if (hardFilter && typeof hardFilter === "object") {
    const src = String(hardFilter.source || "");
    const reason = String(hardFilter.reason || "AX 桥接硬拦截");
    if (src === "poisoned_guard") {
      return { kind: "poisoned_session", reason };
    }
    return { kind: "hard_stop", reason };
  }
  const combined = `${lastAssistantReply}\n${errorBanner}`.toLowerCase();
  if (!combined.trim()) return null;

  if (
    combined.includes("3p_tool_sybill_policy") ||
    combined.includes("policy_decision_deny") ||
    (combined.includes("sybill") && combined.includes("deny")) ||
    (combined.includes("永久拦截") && (combined.includes("run_command") || combined.includes("client:")))
  ) {
    return {
      kind: "poisoned_session",
      reason: "会话触发工具安全策略误判拦截 (3p_tool_sybill_policy / POLICY_DECISION_DENY，单会话上下文受污染，非账号风控)，需标记旧会话并换干净新窗",
    };
  }

  if (
    combined.includes("usage limit") ||
    combined.includes("quota exceeded") ||
    combined.includes("rate limit") ||
    combined.includes("too many requests") ||
    combined.includes("用量限额") ||
    combined.includes("额度已用尽") ||
    combined.includes("达到上限")
  ) {
    return {
      kind: "quota_limit",
      reason: "命中账号额度或限流上限，停止自动重试并等待人工处理",
    };
  }

  if (
    combined.includes("辅助功能权限") ||
    combined.includes("accessibility permission") ||
    combined.includes("请先登录") ||
    combined.includes("sign in to continue") ||
    combined.includes("two-factor") ||
    combined.includes("验证码") ||
    combined.includes("需要密码")
  ) {
    return {
      kind: "system_or_auth",
      reason: "需要系统权限、账号登录或人工认证，停止自动操作",
    };
  }

  return null;
}

export function loadSupervisorConfig({
  axConfigPath = process.env.SWARM_AX_CONFIG || DEFAULT_AX_CONFIG_PATH,
  supervisorConfigPath = path.join(swarmHome(), "supervisor-config.json"),
} = {}) {
  const axCfg = readJsonSafe(axConfigPath, {}) || {};
  const sar = axCfg.swarm_auto_resume || {};
  const override = readJsonSafe(supervisorConfigPath, {}) || {};
  const ovLlm = override.llm || {};

  const llmBaseUrl = String(ovLlm.baseUrl ?? sar.llm_base_url ?? "").trim();
  const llmApiKey = String(ovLlm.apiKey ?? sar.llm_api_key ?? "").trim();
  const llmModel = String(ovLlm.model ?? sar.llm_model ?? "").trim();
  const llmReasoningEffort = String(ovLlm.reasoningEffort ?? sar.llm_reasoning_effort ?? "").trim().toLowerCase();
  const llmTimeoutSec = Math.max(5, Math.min(90, Number(ovLlm.timeoutSec ?? sar.llm_timeout_sec ?? 30) || 30));
  const llmEnabled = typeof ovLlm.enabled === "boolean"
    ? ovLlm.enabled
    : Boolean(sar.llm_enabled && llmBaseUrl && llmApiKey && llmModel);

  let llmHost = "";
  try {
    const resolved = resolveChatCompletionsUrl(llmBaseUrl);
    if (resolved) llmHost = new URL(resolved).host;
  } catch {}

  return {
    enabled: typeof override.enabled === "boolean" ? override.enabled : true,
    bridgeUrl: String(override.bridgeUrl || process.env.SWARM_AX_BRIDGE_URL || DEFAULT_BRIDGE_URL).replace(/\/+$/, ""),
    pollIntervalMs: Math.max(5000, Math.min(120_000, Number(override.pollIntervalMs ?? 15_000) || 15_000)),
    maxGlobalWorkers: Math.max(1, Math.min(20, Number(override.maxGlobalWorkers ?? 6) || 6)),
    maxPerBoardWorkers: Math.max(1, Math.min(8, Number(override.maxPerBoardWorkers ?? 4) || 4)),
    maxRespawnsPerBoard: Math.max(1, Math.min(40, Number(override.maxRespawnsPerBoard ?? 16) || 16)),
    maxResumesPerTask: Math.max(1, Math.min(8, Number(override.maxResumesPerTask ?? 3) || 3)),
    maxManagerWakeupsPerBoard: Math.max(1, Math.min(5, Number(override.maxManagerWakeupsPerBoard ?? 2) || 2)),
    stoppedGraceSec: Math.max(10, Math.min(300, Number(override.stoppedGraceSec ?? 25) || 25)),
    taskCooldownSec: Math.max(30, Math.min(900, Number(override.taskCooldownSec ?? 150) || 150)),
    respawnCooldownSec: Math.max(20, Math.min(600, Number(override.respawnCooldownSec ?? 60) || 60)),
    managerIdleWaitSec: Math.max(15, Math.min(600, Number(override.managerIdleWaitSec ?? 60) || 60)),
    managerWakeupCooldownSec: Math.max(120, Math.min(3600, Number(override.managerWakeupCooldownSec ?? 900) || 900)),
    staleSilenceMinutes: Math.max(5, Math.min(180, Number(override.staleSilenceMinutes ?? 25) || 25)),
    idleBeforeActSec: Math.max(0, Math.min(60, Number(override.idleBeforeActSec ?? 6) || 6)),
    idleBeforeLaunchSec: Math.max(5, Math.min(180, Number(override.idleBeforeLaunchSec ?? 20) || 20)),
    ignoredBoards: Array.isArray(override.ignoredBoards) ? [...new Set(override.ignoredBoards.map((x) => String(x)))] : [],
    llm: {
      enabled: llmEnabled,
      configured: Boolean(llmBaseUrl && llmApiKey && llmModel),
      baseUrl: llmBaseUrl,
      apiKey: llmApiKey,
      model: llmModel,
      reasoningEffort: ["none", "minimal", "low", "medium", "high", "xhigh"].includes(llmReasoningEffort) ? llmReasoningEffort : "",
      timeoutSec: llmTimeoutSec,
      host: llmHost,
    },
  };
}

export function saveSupervisorOverride(patch, supervisorConfigPath = path.join(swarmHome(), "supervisor-config.json")) {
  const cur = readJsonSafe(supervisorConfigPath, {}) || {};
  const next = { ...cur, ...patch };
  atomicWriteJson(supervisorConfigPath, next);
  return next;
}

// ============================================================================
// Rolling Case File & Board Ops Ledger (Strictly under ~/.swarm-mcp/, NEVER in git repo)
// ============================================================================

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
    lastActionAt: Number(caseObj.lastActionAt || 0),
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
    return {
      swarm,
      project: project || "",
      idleSince: base.idleSince ?? null,
      managerWakeups: Number(base.managerWakeups || 0),
      lastManagerWakeAt: Number(base.lastManagerWakeAt || 0),
      managerWakeFailCount: Number(base.managerWakeFailCount || 0),
      wakeFingerprint: base.wakeFingerprint ? String(base.wakeFingerprint) : null,
      respawnCount: Number(base.respawnCount || 0),
      lastRespawnAt: Number(base.lastRespawnAt || 0),
      spawnedNames: Array.isArray(base.spawnedNames) ? base.spawnedNames : [],
      poisonedConversations: Array.isArray(base.poisonedConversations) ? base.poisonedConversations : [],
      conversationIdByAgent: base.conversationIdByAgent && typeof base.conversationIdByAgent === "object" ? base.conversationIdByAgent : {},
      pendingLaunches: Array.isArray(base.pendingLaunches) ? base.pendingLaunches : [],
      completedNotifiedAt: base.completedNotifiedAt ?? null,
      managerCapEscalated: Boolean(base.managerCapEscalated),
    };
  }

  writeBoardOps(project, swarm, ops) {
    const convEntries = Object.entries(ops.conversationIdByAgent || {}).slice(-50);
    const nowMs = Date.now();
    const pending = (ops.pendingLaunches || []).filter((p) => p?.name && typeof p.at === "number" && nowMs - p.at < 180_000).slice(-20);
    const cleaned = {
      ...ops,
      swarm,
      project: project || "",
      spawnedNames: [...new Set((ops.spawnedNames || []).map((x) => String(x)))].slice(-40),
      poisonedConversations: [...new Set((ops.poisonedConversations || []).map((x) => String(x)))].slice(-40),
      conversationIdByAgent: Object.fromEntries(convEntries),
      pendingLaunches: pending,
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
      summary: String(card.summary || "").slice(0, 320),
      recommendation: String(card.recommendation || "").slice(0, 180),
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

// ============================================================================
// Local AX Bridge HTTP Client (reads ~/.swarm-mcp/ax-bridge.token dynamically)
// ============================================================================

export class AxBridgeClient {
  constructor({ baseUrl = DEFAULT_BRIDGE_URL, tokenPath = path.join(swarmHome(), "ax-bridge.token"), fetchFn = fetch } = {}) {
    this.baseUrl = String(baseUrl || DEFAULT_BRIDGE_URL).replace(/\/+$/, "");
    this.tokenPath = tokenPath;
    this.fetchFn = fetchFn;
  }

  readToken() {
    try {
      return fs.readFileSync(this.tokenPath, "utf8").trim();
    } catch {
      return "";
    }
  }

  async request(method, pathname, body = null, { auth = true, timeoutMs = 12_000 } = {}) {
    const headers = {};
    if (auth) {
      const tok = this.readToken();
      if (!tok) return { ok: false, status: 0, error: "bridge_token_missing" };
      headers.authorization = `Bearer ${tok}`;
    }
    let payload;
    if (body !== null && method !== "GET") {
      headers["content-type"] = "application/json";
      payload = JSON.stringify(body);
    }
    try {
      const res = await this.fetchFn(`${this.baseUrl}${pathname}`, {
        method,
        headers,
        body: payload,
        signal: AbortSignal.timeout(timeoutMs),
      });
      const json = await res.json().catch(() => ({ ok: false, error: `http_${res.status}` }));
      return { ...json, status: res.status };
    } catch (err) {
      return { ok: false, status: 0, error: err?.name === "TimeoutError" ? "bridge_timeout" : err?.message || "bridge_unreachable" };
    }
  }

  health() {
    return this.request("GET", "/health", null, { auth: false, timeoutMs: 2500 });
  }

  listSidebar({ allowScroll = false } = {}) {
    const q = allowScroll ? "?allow_scroll=1" : "";
    return this.request("GET", `/sidebar${q}`, null, { auth: true, timeoutMs: 18_000 });
  }

  inspectChat({ conversationId, title, force = false, returnToPrevious = true, allowScroll = true }) {
    return this.request(
      "POST",
      "/inspect-chat",
      {
        conversation_id: conversationId || "",
        title: title || "",
        force: Boolean(force),
        return_to_previous: Boolean(returnToPrevious),
        allow_scroll: Boolean(allowScroll),
      },
      { auth: true, timeoutMs: 18_000 },
    );
  }

  sendReply({ conversationId, title, text, force = false, returnToPrevious = true, dryRun = false }) {
    return this.request(
      "POST",
      "/send-reply",
      {
        conversation_id: conversationId || "",
        title: title || "",
        text: String(text || ""),
        force: Boolean(force),
        return_to_previous: Boolean(returnToPrevious),
        dry_run: Boolean(dryRun),
      },
      { auth: true, timeoutMs: 20_000 },
    );
  }

  clearBlueDot({ conversationId, title, force = false, returnToPrevious = true }) {
    return this.request(
      "POST",
      "/clear-blue-dot",
      {
        conversation_id: conversationId || "",
        title: title || "",
        force: Boolean(force),
        return_to_previous: Boolean(returnToPrevious),
      },
      { auth: true, timeoutMs: 12_000 },
    );
  }
}

// ============================================================================
// External AI Decision & Closeout Briefing Helpers (with deterministic fallbacks)
// ============================================================================

export function extractJsonObjectFromLlm(rawText) {
  let text = String(rawText || "").trim();
  // Strip <think>...</think> blocks cleanly before scanning for JSON braces
  text = text.replace(/<think>[\s\S]*?<\/think>/gi, "").trim();
  const fenced = text.match(/```(?:json)?\s*([\s\S]*?)```/i);
  if (fenced) text = fenced[1].trim();
  const start = text.indexOf("{");
  const end = text.lastIndexOf("}");
  if (start < 0 || end <= start) return null;
  try {
    return JSON.parse(text.slice(start, end + 1));
  } catch {
    return null;
  }
}

export function extractAssistantTextFromOpenAI(json) {
  const msg = json?.choices?.[0]?.message;
  if (!msg) return "";
  if (typeof msg.content === "string") return msg.content;
  if (Array.isArray(msg.content)) {
    return msg.content
      .map((part) => (typeof part === "string" ? part : part?.text || ""))
      .filter(Boolean)
      .join("\n");
  }
  return "";
}

export function buildRelayChatBody(llmCfg, messages, baseMaxTokens = 360) {
  const model = String(llmCfg.model || "");
  const effort = String(llmCfg.reasoningEffort || "").toLowerCase();
  const isReasoningModel = /^(gpt-5|o1|o3|o4)/i.test(model);
  let maxTokens = baseMaxTokens;
  if (effort === "low") maxTokens = Math.max(baseMaxTokens, 1000);
  else if (effort === "medium") maxTokens = Math.max(baseMaxTokens, 1800);
  else if (effort === "high" || effort === "xhigh") maxTokens = Math.max(baseMaxTokens, 2800);

  const body = {
    model,
    messages,
    max_tokens: maxTokens,
  };
  if (!isReasoningModel) {
    body.temperature = 0.15;
  }
  if (effort) {
    body.reasoning_effort = effort;
  }
  return body;
}

export async function callRelayLlm(llmCfg, messages, { baseMaxTokens = 400, fetchFn = fetch } = {}) {
  if (!llmCfg?.enabled || !llmCfg?.configured) return null;
  const url = resolveChatCompletionsUrl(llmCfg.baseUrl);
  if (!url) return null;
  const body = buildRelayChatBody(llmCfg, messages, baseMaxTokens);
  try {
    const res = await fetchFn(url, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        authorization: `Bearer ${llmCfg.apiKey}`,
      },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout((llmCfg.timeoutSec || 30) * 1000),
    });
    if (!res.ok) return null;
    const json = await res.json();
    return extractAssistantTextFromOpenAI(json);
  } catch {
    return null;
  }
}

const MAX_CALLBACK_RECOVERIES_PER_TASK = 6;

export function isSubagentCallbackChannelDrop(text) {
  const raw = String(text || "");
  const lower = raw.toLowerCase();
  if (!lower.trim()) return false;
  // Fail-closed: never hijack a human-decision request or merge conflict as a pure callback channel drop
  const asksHumanDecision =
    lower.includes("人工决策") ||
    lower.includes("请确认") ||
    lower.includes("方案 a") ||
    lower.includes("方案 b") ||
    lower.includes("实质冲突") ||
    lower.includes("无法安全合并");
  if (asksHumanDecision) return false;

  if (
    /未随回调挂载|回调(?:回合)?暂?未挂载本[机地]|暂?未挂载本[机地](?:命令|工具|执行){1,2}通道|恢复本[机地](?:命令|工具|执行){1,2}通道|本[机地](?:命令|工具|执行){1,2}通道[^。\n]{0,24}(?:暂?未挂载|暂不可用|不可用|丢失|断开)/.test(raw) ||
    /client:run_command[^\n]{0,40}未随回调/.test(lower)
  ) {
    return true;
  }

  const hasCallbackCue =
    /automated subagent execution update|云端子代理回调|子代理(?:唤醒)?回调|subagent[^\n]{0,24}(?:callback|wakeup|update)/.test(lower);
  const hasLocalToolDropCue =
    /client:run_command|本[机地](?:命令|工具|执行){1,2}通道|run_command[^\n]{0,30}(?:未挂载|不可用|not attached|unavail|missing)|local[^\n]{0,24}(?:tool|command)[^\n]{0,24}(?:unavail|missing|not attached|drop)/.test(lower);

  return hasCallbackCue && hasLocalToolDropCue;
}

export function effectiveBoardRespawnCap(state, baseCap = 16) {
  const base = Math.max(1, Number(baseCap) || 16);
  const liveTasks = (state?.tasks || []).filter((t) => t.status !== "cancelled").length;
  // Large multi-wave boards (e.g. 20-30 tasks) legitimately need more than 16 total window launches.
  return Math.min(80, Math.max(base, Math.ceil(liveTasks * 1.5)));
}

export function isStepCapHandoffBlocked(task) {
  if (!task || task.status !== "blocked") return false;
  const notes = Array.isArray(task.notes) ? task.notes : [];
  const latestNote = notes.length ? String(notes[notes.length - 1]?.text || "") : "";
  const raw = `${latestNote}\n${String(task.result || "")}`;
  if (!raw.trim()) return false;

  // Fail-closed: never auto-requeue real human-decision, conflict, sandbox/permission, quota, or external blockers.
  const hasRealBlockerCue =
    /人工决策|人工确认|请确认|方案\s*[ab]|实质冲突|无法安全合并|缺少凭证|凭证缺失|缺少\s*api\s*key|api\s*key\s*缺失|外部服务不可用|外部依赖缺失|沙盒拦截|沙盒边界|补充授权|connected\s*folders|用量限额|额度已用尽|quota exceeded|rate limit|需求不明确|需求冲突|权限不足|需要登录/i.test(raw);
  if (hasRealBlockerCue) return false;

  const hasStepCapCue =
    /(?:单轮|单回合|单会话|宿主)?\s*120\s*(?:步|次模型调用)(?:硬)?上限|call\s*(?:11[5-9]|120)\s*\/\s*120|步数(?:硬)?上限|触及\s*120\s*步|max[_\s-]?steps|step[_\s-]?limit|step[_\s-]?cap|policy_decision_deny/i.test(raw);
  const hasHandoffCue =
    /检查点|停靠|续接|新会话|新窗(?:口)?|下一轮|接力|checkpoint|hand\s*off|fresh\s*window|requeue/i.test(raw);

  return hasStepCapCue && hasHandoffCue;
}

export function deterministicTaskFallback({ task, chatSnap, caseFile }) {
  const reply = String(chatSnap?.last_assistant_reply || "");
  const banner = String(chatSnap?.error_banner || "");
  const combined = `${reply}\n${banner}`.toLowerCase();

  const explicitContinueOrStepCap =
    /(?:请\s*回复|回复)\s*[「"『'【]?\s*继续|步数上限|步数触顶|触及\s*120\s*步|120\s*步上限/i.test(combined);
  const asksHumanDecision =
    combined.includes("人工决策") ||
    combined.includes("请确认") ||
    combined.includes("方案 a") ||
    combined.includes("方案 b") ||
    combined.includes("实质冲突") ||
    combined.includes("无法安全合并");

  // Fast-path: desktop host dropped local client:run_command on a cloud subagent callback turn.
  // Recover deterministically without wasting an LLM round-trip or burning abnormal resumeCount budget.
  if (isSubagentCallbackChannelDrop(`${reply}\n${banner}`)) {
    if ((caseFile?.callbackRecoveryCount || 0) >= MAX_CALLBACK_RECOVERIES_PER_TASK) {
      return {
        action: "handover_new_window",
        handoff_brief: `任务 #${task.id}（${task.title}）原窗口多次子代理回调丢本机通道仍未结单，请认领 #${task.id} 核验工作区改动并完成验证与 swarmctl done。`,
        reason: `子代理回调丢本机通道自动恢复已达 ${MAX_CALLBACK_RECOVERIES_PER_TASK} 次上限，换干净新窗口接力`,
        source: "rules_subagent_callback",
        skipLlm: true,
      };
    }
    return {
      action: "reply_current",
      reply: `继续：本地命令通道已恢复。请直接基于刚刚收到的子代理返回结果继续完成 #${task.id} 剩余步骤与验证，完成后执行 swarmctl done --task ${task.id}（若看板开启必审请附带 --review 与 --review-ref），不要重复调用同一子代理。`,
      reason: "检测到云端子代理回调未挂载本地命令通道，确定性秒回恢复通道（不计入异常续跑上限）",
      source: "rules_subagent_callback",
      skipLlm: true,
      preserveResumeBudget: true,
    };
  }

  if (
    !asksHumanDecision && (
      combined.includes("remote_tool_device_unreachable") ||
      combined.includes("client stream disconnected") ||
      combined.includes("connection reset") ||
      combined.includes("stream closed") ||
      explicitContinueOrStepCap ||
      combined.includes("max steps") ||
      combined.includes("step limit") ||
      combined.includes("网络错误") ||
      combined.includes("网络连接已中断") ||
      combined.includes("something went wrong") ||
      (banner && !reply.trim())
    )
  ) {
    if ((caseFile?.resumeCount || 0) >= 2) {
      return {
        action: "handover_new_window",
        handoff_brief: `任务 #${task.id}（${task.title}）原窗口多次断流，请用 swarmctl claim 或直接接手检查当前改动并完成验证与 swarmctl done。`,
        reason: "连续断流已达 2 次，直接换干净新窗口接力",
        source: "rules",
      };
    }
    return {
      action: "reply_current",
      reply: `继续完成 #${task.id} 剩余步骤并运行验证，通过后提交 swarmctl done。`,
      reason: "检测到工具断流/步数上限/网络错误，原窗口发送续跑指令",
      source: "rules",
    };
  }

  if (
    combined.includes("[swarm_idle]") ||
    combined.includes("已提交结单") ||
    combined.includes("已完成任务") ||
    combined.includes("swarmctl done") && combined.includes("exit 0")
  ) {
    return {
      action: "mark_done_and_clear",
      reason: "对话已回复完成或空闲",
      source: "rules",
    };
  }

  if (asksHumanDecision) {
    return {
      action: "escalate_human",
      card_title: `${task.assignee || "Worker"} · #${task.id} 等待决策`,
      card_summary: reply.slice(-260) || "Worker 提出冲突或方案分歧，等待人工确认。",
      reason: "检测到冲突或人工决策请求",
      source: "rules",
    };
  }

  // Worker wrote a final report (four-section format / verified exit codes / "next: swarmctl status/done")
  // but the board still shows in_progress -> it forgot `swarmctl done`. Nudge it to submit (or mark blocked).
  if (looksLikeFinalReport(combined)) {
    return {
      action: "mark_done_and_clear",
      reason: "会话已输出收尾汇报但看板仍为 in_progress（漏提交 swarmctl done）",
      source: "rules",
    };
  }

  // Idle composer, no disconnect / decision signal: the worker's turn simply ended while the task is still open.
  // Escalating to a human here silently stalls the board, so default to the safe, idempotent done-or-continue nudge.
  return {
    action: "mark_done_and_clear",
    reason: "会话空闲且无断流/决策信号，任务仍为 in_progress：催其补交 swarmctl done 或继续完成",
    source: "rules",
  };
}

export function looksLikeFinalReport(text) {
  const t = String(text || "").toLowerCase();
  if (!t.trim()) return false;
  return (
    /【已验证通过的闭环功能】|【唯一\s*p0\s*下一步】|【核心改动文件】|【真实阻塞点】/.test(t) ||
    /swarmctl\s+(status|done)[^\n]{0,160}(核实|核验|确认|落盘|结单)/.test(t) ||
    /(已落盘|已结单|提交结单|闭环交付|全部(完成|通过)|验证通过)[^\n]{0,80}(exit|rc)\s*[=:]?\s*0/.test(t)
  );
}

export function buildDoneOrContinueNudge(taskId) {
  return `看板上 #${taskId} 仍处于 in_progress：若改动与校验已完成，请立即执行 swarmctl done --task ${taskId} 提交结单；若尚未完成请继续执行剩余步骤；若遇真实阻塞请用 swarmctl done --task ${taskId} --status blocked 写明原因。`;
}

export function parseSupervisorPrescription(rawText) {
  const obj = extractJsonObjectFromLlm(rawText);
  if (!obj || typeof obj !== "object") return null;
  const allowed = new Set(["reply_current", "handover_new_window", "defer_wait", "mark_done_and_clear", "escalate_human"]);
  const action = String(obj.action || "").trim();
  if (!allowed.has(action)) return null;

  const reason = String(obj.reason || "Supervisor 决策").trim().slice(0, 180);
  if (action === "reply_current") {
    const check = sanitizeReplyText(obj.reply, "继续完成当前任务并验证后提交 swarmctl done");
    if (!check.ok) {
      return { action: "reply_current", reply: "继续", reason: `${reason} (已归一化安全续跑文本)`, source: "llm" };
    }
    return { action, reply: check.text, reason, source: "llm" };
  }
  if (action === "handover_new_window") {
    const brief = String(obj.handoff_brief || obj.reply || "").trim().slice(0, 420);
    return { action, handoff_brief: brief, reason, source: "llm" };
  }
  if (action === "escalate_human") {
    return {
      action,
      card_title: String(obj.card_title || "需要人工确认").trim().slice(0, 100),
      card_summary: String(obj.card_summary || reason).trim().slice(0, 300),
      recommendation: String(obj.recommendation || "").trim().slice(0, 160),
      reason,
      source: "llm",
    };
  }
  return { action, reason, source: "llm" };
}

export function buildDeterministicCloseoutBriefing(state, reason, gitStat = "") {
  const live = (state.tasks || []).filter((t) => t.status !== "cancelled");
  const done = live.filter((t) => t.status === "done");
  const review = live.filter((t) => t.status === "review");
  const blocked = live.filter((t) => t.status === "blocked");
  const todo = live.filter((t) => t.status === "todo");

  const lines = [
    `目标：${String(state.goal || state.swarm).slice(0, 160)}`,
    `进度：done=${done.length}/${live.length}, review=${review.length}, blocked=${blocked.length}, todo=${todo.length}（${reason}）`,
  ];
  if (review.length) {
    lines.push(
      "待评审项：",
      ...review.slice(0, 6).map((t) => `- #${t.id} ${t.title} (${t.assignee || "unassigned"}): ${String(t.result || "").slice(0, 100)}`),
    );
  }
  if (blocked.length) {
    lines.push(
      "受阻项：",
      ...blocked.slice(0, 6).map((t) => `- #${t.id} ${t.title} (${t.assignee || "unassigned"}): ${String(t.result || (t.notes?.at(-1)?.text) || "无说明").slice(0, 120)}`),
    );
  }
  if (todo.length) {
    lines.push(
      "剩余未领项：",
      ...todo.slice(0, 4).map((t) => `- #${t.id} ${t.title} (deps=${(t.dependsOn || []).join(",") || "none"})`),
    );
  }
  if (done.length) {
    lines.push(
      "已完成摘要（最近 5 项）：",
      ...done.slice(-5).map((t) => `- #${t.id} ${String(t.title).slice(0, 48)}: ${String(t.result || "done").slice(0, 72)}`),
    );
  }
  if (gitStat) {
    lines.push(`工作区变更统计：\n${gitStat.slice(0, 320)}`);
  }
  return lines.join("\n").slice(0, 1450);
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
    return (t.dependsOn || []).every((id) => tasks.find((x) => x.id === id)?.status === "done");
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

export function nextFreshWorkerName(state, { role = "worker", swarm = null, reservedNames = [], sidebarEntries = [] } = {}) {
  const prefix = swarmNamePrefix(swarm ?? state?.swarm ?? "default", role);
  const prefixLow = prefix.toLowerCase();
  let maxIdx = 0;

  const scan = (raw) => {
    const clean = normalizeWorkerName(raw);
    if (!clean.startsWith(prefixLow)) return;
    const suffix = clean.slice(prefixLow.length);
    if (/^\d+$/.test(suffix)) {
      const n = Number(suffix);
      if (n > maxIdx) maxIdx = n;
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

export function activePendingLaunches(ops, state, nowMs = Date.now(), ttlMs = 95_000) {
  const list = Array.isArray(ops?.pendingLaunches) ? ops.pendingLaunches : [];
  const inProgAssignees = new Set(
    (state?.tasks || []).filter((t) => t.status === "in_progress" && t.assignee).map((t) => normalizeWorkerName(t.assignee)),
  );
  return list.filter((p) => {
    if (!p?.name || typeof p.at !== "number") return false;
    if (nowMs - p.at > ttlMs) return false;
    const norm = normalizeWorkerName(p.name);
    // Once the newly launched worker has claimed an in_progress task, it is counted via tasks, not pendingLaunches
    if (inProgAssignees.has(norm)) return false;
    // If the worker joined AND already completed or went idle after launch, no longer pending claim
    const agent = state?.agents?.[p.name] || state?.agents?.[norm];
    if (agent && Date.parse(agent.lastSeen || 0) > p.at + 5000) return false;
    return true;
  });
}

function extractBoardTitleTokens(swarmName) {
  const sw = String(swarmName || "").trim().toLowerCase();
  if (!sw || sw === "default") return [];
  const cleaned = sw
    .replace(/与|和|及|的|统一|终版|重构|项目|任务|开发|系统|架构|方案|执行|结项|设计|闭环|模式|功能/g, " ")
    .replace(/[-_/\s·•()（）【】[\]]+/g, " ")
    .trim();
  if (!cleaned) return [sw];
  const tokens = [];
  for (const part of cleaned.split(/\s+/)) {
    if (!part) continue;
    // Separate ASCII runs and CJK runs so "api网关" becomes ["api", "网关"]
    const matches = part.match(/[a-z0-9]{2,}|[\u4e00-\u9fff]{2,}/g) || [];
    for (const m of matches) {
      if (m.length >= 2) tokens.push(m);
    }
  }
  return [...new Set(tokens)];
}

export function sidebarTitleMatchesBoard(title, swarmName) {
  const sw = String(swarmName || "").trim().toLowerCase();
  const tLow = String(title || "").trim().toLowerCase();
  if (!tLow || !sw || sw === "default") return false;
  if (tLow.startsWith(`${sw}-`) || tLow.includes(sw)) return true;
  const tokens = extractBoardTitleTokens(sw);
  if (!tokens.length) return false;
  const matched = tokens.filter((tok) => tLow.includes(tok));
  if (tokens.length === 1) return matched.length === 1 && tokens[0].length >= 2;
  // Require all tokens when there are 2 core tokens (e.g. "表单"+"错误"), or >= 60% when 3+
  const need = tokens.length === 2 ? 2 : Math.ceil(tokens.length * 0.6);
  return matched.length >= need;
}

function sidebarHasStreamingForBoard(sidebarEntries, state, ops, knownWorkers) {
  const mappedIds = new Set(Object.values(ops?.conversationIdByAgent || {}).filter(Boolean));
  return (sidebarEntries || []).some((e) => {
    if (!e.is_in_progress) return false;
    if (mappedIds.has(e.id)) return true;
    const tLow = String(e.title || "").trim().toLowerCase();
    if (!tLow) return false;
    if (knownWorkers?.has(tLow)) return true;
    if (sidebarTitleMatchesBoard(tLow, state?.swarm)) return true;
    return false;
  });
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
  let pendingPool = activePendingLaunches(ops, state, nowMs).length;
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
    (e) => e?.is_in_progress && (!e.id || !usedSidebarIds.has(e.id)) && sidebarTitleMatchesBoard(e.title, state?.swarm),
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
    triggerReason = `有 ${review.length} 项任务待评审（done ${done.length}/${live.length}），需终验核查`;
  } else if (runnable === 0 && done.length === live.length) {
    triggerKind = "manager_final_finish";
    triggerReason = `全部 ${done.length}/${live.length} 项任务已 done，尚缺 Manager 终验与 swarmctl finish 结项`;
  } else if (runnable === 0 && blocked.length > 0 && done.length >= Math.max(1, Math.floor(live.length * 0.5))) {
    triggerKind = "manager_blocked_triage";
    triggerReason = `已完成 ${done.length}/${live.length}，剩余 ${blocked.length} 项 blocked 无可执行波次，需 Manager 介入处置`;
  } else if (runnable === 0 && todo.length > 0 && todo.every((t) => String(t.assignee || "").toLowerCase() === "manager")) {
    triggerKind = "manager_assigned_tail";
    triggerReason = `仅剩 ${todo.length} 项归属 Manager 的收尾任务，需唤醒终验 Manager`;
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

export function findRenamedBlueDotCandidates(entries, swarmName, conversationIdByAgent = {}, maxCandidates = 2) {
  const sw = String(swarmName || "").trim().toLowerCase();
  if (!sw || sw === "default") return [];
  const stem = sw.length >= 5 ? sw.slice(0, Math.min(6, sw.length)) : sw;
  const usedIds = new Set(Object.values(conversationIdByAgent || {}).filter(Boolean));

  const hits = [];
  for (const e of (entries || []).slice(0, 18)) {
    if (!e || e.is_in_progress || e.is_flagged || !e.is_ready) continue;
    if (usedIds.has(e.id)) continue;
    const tLow = String(e.title || "").trim().toLowerCase();
    if (!tLow) continue;
    // Skip chats that explicitly belong to a named worker/mgr suffix (like xxx-w2 or xxx-mgr-1)
    if (/-(w\d+|mgr-\d+|rev\d+)$/i.test(tLow)) continue;
    if (tLow.includes(sw) || (stem.length >= 4 && tLow.includes(stem)) || sidebarTitleMatchesBoard(tLow, swarmName)) {
      hits.push(e);
      if (hits.length >= maxCandidates) break;
    }
  }
  return hits;
}

function escapeRegExp(s) {
  return String(s).replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function titleContainsExactAgent(title, targetLower) {
  const t = String(title || "").trim().toLowerCase();
  if (!t || !targetLower) return false;
  if (t === targetLower) return true;
  const re = new RegExp(`(^|[^a-z0-9_-])${escapeRegExp(targetLower)}($|[^a-z0-9_-])`, "i");
  return re.test(t);
}

export function matchSidebarForAssignee(entries, assignee, conversationIdByAgent = {}) {
  const raw = String(assignee || "").trim();
  const target = raw.toLowerCase();
  if (!target) return { entry: null, matchedBy: "none" };
  const mappedId = conversationIdByAgent?.[raw] || conversationIdByAgent?.[target];
  const byId = mappedId ? entries.find((e) => e.id === mappedId) : null;

  // Self-heal stale/mismatched conversationId: if a live streaming/flagged sidebar entry explicitly carries
  // this exact agent signature in its title while the mapped ID is missing or idle, prefer the live session!
  const liveMention = entries.find((e) => (e.is_in_progress || e.is_flagged) && titleContainsExactAgent(e.title, target));
  if (liveMention && (!byId || (byId.id !== liveMention.id && !byId.is_in_progress && !byId.is_flagged))) {
    return { entry: liveMention, matchedBy: "live_title_rebind", reboundFrom: byId?.id || mappedId || null };
  }

  if (byId) return { entry: byId, matchedBy: "id" };
  const exact = entries.find((e) => String(e.title || "").trim().toLowerCase() === target);
  if (exact) return { entry: exact, matchedBy: "title" };
  const mention = entries.find((e) => titleContainsExactAgent(e.title, target));
  if (mention) return { entry: mention, matchedBy: "title_mention" };
  const prefix = entries.find((e) => {
    const t = String(e.title || "").trim().toLowerCase();
    return t && t.length >= Math.min(target.length, 8) && target.startsWith(t);
  });
  if (prefix) return { entry: prefix, matchedBy: "prefix" };
  return { entry: null, matchedBy: "none" };
}

// ============================================================================
// Main SwarmSupervisor Coordinator
// ============================================================================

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
  } = {}) {
    this.homeDir = homeDir;
    this.ignoreTempProjects = Boolean(ignoreTempProjects);
    this.axConfigPath = axConfigPath;
    this.supervisorConfigPath = path.join(homeDir, "supervisor-config.json");
    this.store = new SupervisorCaseStore(homeDir);
    this.launchFn = launchFn;
    this.launchManagerFn = launchManagerFn;
    this.notifyFn = notifyFn;
    this.isLaunchBusyFn = isLaunchBusyFn;
    this.setLaunchBusyFn = setLaunchBusyFn;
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
    this.stoppedFirstSeen = new Map();
    this.missingStreaks = new Map();
    this.lastScanAt = null;
    this.lastError = null;
    this.lastBridgeHealth = { ok: false, authorized: false, error: "not_checked" };
    this.lastSidebarEntries = [];
    this.lastSidebarAt = 0;
    this.lastSlots = { globalActive: 0, maxGlobal: this.config.maxGlobalWorkers, perBoard: {} };
    this.lastBoardStates = [];
    this.lastConflicts = [];
    this.foregroundBlockedSince = 0;
    this.foregroundBlockedNotifiedAt = 0;
    this.skipStats = { lastReason: null, lastAt: null, counts: {} };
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
        summary: `已连续 ${Math.round((nowMs - this.foregroundBlockedSince) / 60_000)} 分钟检测到用户在操作电脑，开新窗/唤醒 Manager 需要约 ${this.config.idleBeforeLaunchSec} 秒无键鼠空闲（后台续跑与催单不受影响）`,
      });
      this.notifyFn("Supervisor · 等待空闲开窗", `需要约 ${this.config.idleBeforeLaunchSec} 秒不动键鼠来拉起新窗口（当前空闲 ${Math.round(idleSeconds)} 秒）。`);
    }
  }

  getBoardRuntimeStatus(project, swarm, state, nowMs = Date.now()) {
    const sidebarFresh = Array.isArray(this.lastSidebarEntries)
      && this.lastSidebarAt > 0
      && nowMs - this.lastSidebarAt < 60_000
      && Boolean(this.lastBridgeHealth?.ok && this.lastBridgeHealth?.authorized);
    const ops = this.store.readBoardOps(project || null, swarm || "default");
    return classifyBoardInProgressTasks(state, {
      sidebarEntries: sidebarFresh ? this.lastSidebarEntries : [],
      sidebarFresh,
      ops,
      nowMs,
    });
  }

  getBoardLiveAgents(project, swarm, state, nowMs = Date.now()) {
    const sidebarFresh = Array.isArray(this.lastSidebarEntries)
      && this.lastSidebarAt > 0
      && nowMs - this.lastSidebarAt < 60_000
      && Boolean(this.lastBridgeHealth?.ok && this.lastBridgeHealth?.authorized);
    const streamingAgents = new Set();
    if (!sidebarFresh || !state?.agents) return { sidebarFresh, streamingAgents };
    const ops = this.store.readBoardOps(project || null, swarm || "default");
    const convMap = ops?.conversationIdByAgent || {};
    const genericNames = new Set(["manager", "worker", "reviewer", "agent", "assistant"]);
    for (const name of Object.keys(state.agents)) {
      const mappedId = convMap?.[name] || convMap?.[name.toLowerCase()];
      if (genericNames.has(name.toLowerCase()) && !mappedId) continue;
      const { entry } = matchSidebarForAssignee(this.lastSidebarEntries, name, convMap);
      if (entry?.is_in_progress) streamingAgents.add(name);
    }
    return { sidebarFresh, streamingAgents };
  }

  reloadConfig() {
    this.config = loadSupervisorConfig({ axConfigPath: this.axConfigPath, supervisorConfigPath: this.supervisorConfigPath });
    this.bridge.baseUrl = this.config.bridgeUrl;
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
      this.store.appendTimeline({ kind: "control", summary: "Supervisor 已手动暂停（GeminiAXBridge 接管本地续跑）" });
    } else {
      this.store.appendTimeline({ kind: "control", summary: "Supervisor 已恢复自动调度" });
      this.runCycle({ force: false }).catch(() => {});
    }
    return this.getState();
  }

  async triggerScanNow() {
    return this.runCycle({ force: true });
  }

  dismissCard(cardId) {
    const ok = this.store.dismissCard(cardId);
    if (ok) this.store.appendTimeline({ kind: "card", summary: `已归档人工确认卡 ${cardId}` });
    return { ok, cards: this.store.readCards() };
  }

  async executeCardAction(cardId, actionType) {
    const card = this.store.readCards().find((c) => c.id === cardId);
    if (!card) return { ok: false, error: "card_not_found" };

    if (actionType === "dismiss") {
      this.store.dismissCard(cardId);
      return { ok: true, message: "已忽略该提醒卡片" };
    }
    if (actionType === "reply_continue") {
      const r = await this.bridge.sendReply({
        conversationId: card.conversationId,
        title: card.assignee,
        text: "请按当前方案继续完成剩余步骤并验证后提交 swarmctl done。",
        force: true,
        returnToPrevious: true,
      });
      if (r.ok) {
        this.store.dismissCard(cardId);
        this.store.appendTimeline({ kind: "human_action", swarm: card.swarm, taskId: card.taskId, summary: `人工确认：向 ${card.assignee} 发送继续指令` });
      }
      return r;
    }
    if (actionType === "handover_new_window") {
      const res = await this._launchHandoverWorker({
        project: card.project,
        swarm: card.swarm,
        taskId: card.taskId,
        handoffBrief: `接管原受阻/中毒任务 #${card.taskId || ""}：${card.summary}`,
        reason: "人工点击卡片触发换新窗接管",
      });
      if (res.ok) this.store.dismissCard(cardId);
      return res;
    }
    if (actionType === "wake_manager") {
      const res = await this.wakeManagerForBoard(card.project, card.swarm, { force: true, customReason: "人工从确认卡唤醒终验 Manager" });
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

  async wakeManagerForBoard(project, swarm, { force = true, customReason = "手动唤醒终验 Manager" } = {}) {
    if (this.isLaunchBusyFn()) {
      return { ok: false, error: "launch_in_progress", message: "当前正在拉起窗口，请几秒后再试。" };
    }
    const store = await this.openStoreFn(swarm, project);
    const state = await store.view();
    if (state.finishedAt && !force) {
      return { ok: false, error: "already_finished", message: "该看板已结项。" };
    }
    const ops = this.store.readBoardOps(state.project || project, state.swarm || swarm);
    const nextIdx = (ops.managerWakeups || 0) + 1;
    const mgrName = `${state.swarm || swarm}-mgr-${nextIdx}`;
    const briefing = await this.synthesizeCloseoutBriefing(state, customReason);

    this.setLaunchBusyFn(true);
    try {
      const res = await this.launchManagerFn({
        name: mgrName,
        project: state.project || project,
        swarm: state.swarm || swarm,
        briefing,
        reason: customReason,
        autoSend: true,
        autoRename: false,
        returnToPreviousChat: true,
        ignoreKeyboardGuard: Boolean(force),
      });
      if (res.ok) {
        const doneAt = Date.now();
        const convId = res.results?.[0]?.conversationId || null;
        ops.managerWakeups = nextIdx;
        ops.lastManagerWakeAt = doneAt;
        ops.managerWakeFailCount = 0;
        ops.idleSince = null;
        ops.spawnedNames = [...(ops.spawnedNames || []), mgrName];
        if (convId) ops.conversationIdByAgent[mgrName] = convId;
        ops.pendingLaunches = [...(ops.pendingLaunches || []), { name: mgrName, at: doneAt, conversationId: convId, role: "manager" }];
        this.store.writeBoardOps(state.project || project, state.swarm || swarm, ops);
        recordRecentReservations(state.project || project, state.swarm || swarm, [mgrName]);
        this.store.clearCardsFor({ project: state.project || project, swarm: state.swarm || swarm });
        this.store.appendTimeline({
          kind: "wake_manager",
          swarm: state.swarm || swarm,
          summary: `已拉起终验 Manager「${mgrName}」(${customReason})`,
        });
        this.notifyFn(`Supervisor · 已唤醒终验 Manager`, `看板「${state.swarm || swarm}」已开启 ${mgrName} 执行最后核查与结项。`);
      } else if (res.code === "USER_KEYBOARD_ACTIVE") {
        // Polite defer: keyboard is active (held key or input within 5s); never penalize fail count or cooldown.
        this._noteSkip("user_keyboard_active");
      } else {
        const failAt = Date.now();
        ops.lastManagerWakeAt = failAt;
        ops.managerWakeFailCount = (ops.managerWakeFailCount || 0) + 1;
        if (!force && ops.managerWakeFailCount >= 2) {
          ops.managerCapEscalated = true;
          ops.managerWakeups = Math.max(ops.managerWakeups || 0, this.config.maxManagerWakeupsPerBoard);
          this.store.upsertCard({
            dedupKey: `mgrfail:${boardKey(state.project || project, state.swarm || swarm)}`,
            severity: "warn",
            swarm: state.swarm || swarm,
            project: state.project || project,
            title: `看板「${state.swarm || swarm}」自动唤醒终验 Manager 连续失败`,
            summary: `连续 ${ops.managerWakeFailCount} 次拉起失败（${res.message || res.code || "FAILED"}），为避免反复抢占前台窗口焦点，已暂停自动唤醒。`,
            recommendation: "请检查 Gemini App 窗口是否正常展开，随后手动点击下方按钮唤醒或直接完成结项。",
            actions: [
              { id: "wake_manager", label: "👑 手动唤醒终验 Manager" },
              { id: "dismiss", label: "忽略" },
            ],
          });
        }
        this.store.writeBoardOps(state.project || project, state.swarm || swarm, ops);
        this.store.appendTimeline({
          kind: "warn",
          swarm: state.swarm || swarm,
          summary: `拉起终验 Manager「${mgrName}」失败 (第 ${ops.managerWakeFailCount} 次): ${res.message || res.code}，已进入冷却防反复抢焦点`,
        });
      }
      return { ...res, managerName: mgrName, briefing };
    } finally {
      this.setLaunchBusyFn(false);
    }
  }

  async synthesizeCloseoutBriefing(state, reason) {
    const gitStat = readGitBrief(state.project, "stat");
    const fallback = buildDeterministicCloseoutBriefing(state, reason, gitStat);
    if (!this.config.llm.enabled || !this.config.llm.configured) return fallback;

    const prompt = [
      "你是本地多 Agent 工程看板的「Supervisor」。当前看板已进入终验阶段，请把下面的原始事实浓缩为一份 <= 600 字的中文《阶段终验简报》，交给新打开的干净终验 Manager 窗口。",
      "要求：只陈述客观进度、待评审项、受阻根因与需验证的收口重点；严禁编造新需求或 P2/P3 扩展任务；直接输出纯中文要点，不要输出 JSON 或多余客套。",
      "",
      fallback,
    ].join("\n");

    const aiText = await callRelayLlm(
      this.config.llm,
      [{ role: "user", content: prompt }],
      { baseMaxTokens: 500, fetchFn: this.fetchFn },
    );
    const cleaned = String(aiText || "").replace(/<think>[\s\S]*?<\/think>/gi, "").trim();
    return cleaned.length >= 40 ? cleaned.slice(0, 1450) : fallback;
  }

  async decideInterruptedTask({ state, task, chatSnap, caseFile, loadedBoards = [] }) {
    const fallback = deterministicTaskFallback({ task, chatSnap, caseFile });
    const composerReady = Boolean(
      !chatSnap?.is_streaming &&
      (chatSnap?.has_composer ?? true) &&
      (chatSnap?.composer_draft_empty ?? true),
    );
    // Deterministic fast-path (e.g. cloud subagent callback dropped local tool channel):
    // skip the external LLM round-trip when the composer is already idle & ready.
    if (fallback?.skipLlm && composerReady) return fallback;
    if (!this.config.llm.enabled || !this.config.llm.configured) return fallback;

    const lockInfo = collectProjectLocks(
      loadedBoards.length ? loadedBoards : [{ state }],
      state.project || null,
      state.swarm || "default",
      task.assignee || "",
    );
    const gitShort = readGitBrief(state.project, "status");

    const sanitizedChronicle = (caseFile?.chronicle || []).slice(-5).map((item) => ({
      ...item,
      note: String(item?.note || "").replace(/\bis_ready=/g, "unread_dot="),
    }));

    const briefPayload = {
      board: state.swarm,
      goal: String(state.goal || "").slice(0, 180),
      task: { id: task.id, title: task.title, assignee: task.assignee, progress: task.progress || 0 },
      case_history: {
        resume_count: caseFile?.resumeCount || 0,
        callback_recovery_count: caseFile?.callbackRecoveryCount || 0,
        handover_count: caseFile?.handoverCount || 0,
        nudge_count: caseFile?.nudgeCount || 0,
        chronicle: sanitizedChronicle,
      },
      other_agent_locks: lockInfo.sameBoard,
      cross_board_project_locks: lockInfo.crossBoard,
      cross_board_lock_conflicts: lockInfo.conflicts.slice(0, 5),
      git_status_head: gitShort,
      chat_snapshot: {
        is_streaming: Boolean(chatSnap?.is_streaming),
        has_composer: Boolean(chatSnap?.has_composer ?? true),
        composer_draft_empty: Boolean(chatSnap?.composer_draft_empty ?? true),
        composer_ready: composerReady,
        error_banner: chatSnap.error_banner || "",
        last_assistant_reply: String(chatSnap.last_assistant_reply || "").slice(-1100),
      },
    };

    const sys = [
      "你是 Swarm Supervisor，负责监控并自动恢复 Gemini Desktop App 中因断流、超步或卡顿而中断的 Worker 任务。",
      "重要判定规则：只要 chat_snapshot.composer_ready=true 且 is_streaming=false，就说明该会话已完全空闲且输入框可立即接收回复！unread_dot=false 仅代表侧边栏未读蓝点已被查看，绝不代表会话不可接收回复，禁止据此返回 defer_wait！",
      "你只能输出一个严格 JSON 对象，不要附加任何解释或 Markdown。action 必须是以下 5 选 1：",
      '1) {"action":"reply_current","reply":"简短中文续跑指令(<=120字，严禁任何破坏性shell命令)","reason":"原因"} — 适合明确断流/步数上限/工具超时/Worker明确要求回复继续且原窗口健康。',
      '2) {"action":"handover_new_window","handoff_brief":"给新窗口的<=260字中文交接摘要","reason":"原因"} — 适合原窗口已连续多次断流、上下文污染或卡死，需要干净新窗接力。',
      '3) {"action":"defer_wait","reason":"原因"} — 仅适合输入框未就绪/仍有草稿/明显还在等待外部前置依赖时暂缓一轮。',
      '4) {"action":"mark_done_and_clear","reason":"原因"} — 适合确认该窗口已答完/提交完成/空闲。',
      '5) {"action":"escalate_human","card_title":"<=40字标题","card_summary":"<=180字事实摘要","recommendation":"1句建议","reason":"原因"} — 仅适合 Worker 明确请求人工决策（方案 A/B、实质冲突、外部凭证缺失）时。',
      "补充判定：看板上该任务仍为 in_progress；若 last_assistant_reply 是收尾汇报（如【已验证通过的闭环功能】/【唯一 P0 下一步】或建议运行 swarmctl status 核实结单），说明 Worker 漏提交 swarmctl done，必须返回 mark_done_and_clear；会话空闲但信息不足时也返回 mark_done_and_clear（将发送「完成则结单、未完成则继续」的安全催单），禁止仅因把握不足就 escalate_human。",
    ].join("\n");

    const raw = await callRelayLlm(
      this.config.llm,
      [
        { role: "system", content: sys },
        { role: "user", content: JSON.stringify(briefPayload) },
      ],
      { baseMaxTokens: 420, fetchFn: this.fetchFn },
    );
    const parsed = parseSupervisorPrescription(raw);
    // Guardrail: with an idle ready composer and zero lock conflicts, never let an overly cautious LLM
    // defer_wait / escalate_human stall an open task when deterministic rules found an actionable recovery
    // (explicit step-cap continue, or the done-or-continue nudge). Only explicit human-decision requests
    // (which deterministic rules themselves map to escalate_human) may reach a human card.
    if (
      (parsed?.action === "defer_wait" || parsed?.action === "escalate_human") &&
      (fallback?.action === "reply_current" || fallback?.action === "mark_done_and_clear") &&
      composerReady &&
      lockInfo.conflicts.length === 0
    ) {
      return {
        ...fallback,
        reason: `${fallback.reason}（已覆盖保守 ${parsed.action}）`,
      };
    }
    return parsed || fallback;
  }

  async _releaseTaskForHandover(store, taskId, reason) {
    if (taskId == null || typeof store?.update !== "function") return { released: false };
    let released = false;
    let oldAssignee = null;
    let unlockedCount = 0;
    try {
      await store.update((st) => {
        const task = (st.tasks || []).find((t) => t.id === taskId);
        if (!task || task.status !== "in_progress") return;
        oldAssignee = task.assignee || null;
        const nowIso = new Date().toISOString();
        task.status = "todo";
        task.assignee = null;
        task.updatedAt = nowIso;
        if (!Array.isArray(task.notes)) task.notes = [];
        task.notes.push({
          by: "supervisor",
          at: nowIso,
          text: `原窗口 ${oldAssignee || "unknown"} 已中断/失联，Supervisor 已释放任务与文件锁交由新窗接力：${String(reason || "").slice(0, 140)}`,
        });

        // Release locks belonging to this task (or held exclusively by oldAssignee when it owns no other in_progress task)
        const oldHasOtherActive = oldAssignee
          ? (st.tasks || []).some((t) => t.id !== taskId && t.status === "in_progress" && t.assignee === oldAssignee)
          : false;
        for (const [lockPath, lockInfo] of Object.entries(st.locks || {})) {
          if (lockInfo?.taskId === taskId || (oldAssignee && !oldHasOtherActive && lockInfo?.by === oldAssignee)) {
            delete st.locks[lockPath];
            unlockedCount++;
          }
        }
        pushEvent(st, "supervisor", "task_returned", `supervisor returned #${taskId} from ${oldAssignee || "unknown"} to todo for handover (unlocked ${unlockedCount})`);
        released = true;
      });
    } catch {
      return { released: false };
    }
    return { released, oldAssignee, unlockedCount };
  }

  async _launchHandoverWorker({ project, swarm, taskId, handoffBrief, reason, sidebarEntries = [] }) {
    if (this.isLaunchBusyFn()) {
      return { ok: false, error: "launch_in_progress" };
    }
    const store = await this.openStoreFn(swarm, project);
    // CRITICAL business closure: release stuck in_progress task back to todo & unlock old files BEFORE opening the handover window,
    // otherwise the fresh worker's `swarmctl claim` gets [SWARM_IDLE] and exits empty-handed!
    const releaseRes = await this._releaseTaskForHandover(store, taskId, reason);
    const state = await store.view();
    const proj = state.project || project;
    const sw = state.swarm || swarm;
    const ops = this.store.readBoardOps(proj, sw);
    const recent = [...readRecentReservations(proj, sw), ...(ops.spawnedNames || [])];
    const nextName = nextFreshWorkerName(state, { role: "worker", swarm: sw, reservedNames: recent, sidebarEntries });

    this.setLaunchBusyFn(true);
    try {
      const res = await this.launchFn({
        workers: [{ name: nextName, role: "worker", mode: "cli", focus: handoffBrief }],
        project: proj,
        swarm: sw,
        mode: "cli",
        autoSend: true,
        autoRename: false,
        returnToPreviousChat: true,
        requireReview: isReviewRequired(state),
      });
      if (res.ok) {
        const doneAt = Date.now();
        const convId = res.results?.[0]?.conversationId || null;
        ops.respawnCount = (ops.respawnCount || 0) + 1;
        ops.lastRespawnAt = doneAt;
        ops.spawnedNames = [...(ops.spawnedNames || []), nextName];
        if (convId) ops.conversationIdByAgent[nextName] = convId;
        ops.pendingLaunches = [...(ops.pendingLaunches || []), { name: nextName, at: doneAt, conversationId: convId, role: "worker" }];
        this.store.writeBoardOps(proj, sw, ops);
        recordRecentReservations(proj, sw, [nextName]);
        if (taskId != null) this.store.clearCardsFor({ project: proj, swarm: sw, taskId });
        const releaseTag = releaseRes.released ? `（已自动退回 todo 并释放 ${releaseRes.unlockedCount} 个旧锁）` : "";
        this.store.appendTimeline({
          kind: "handover",
          swarm: sw,
          taskId,
          summary: `已开新窗「${nextName}」接力 #${taskId || "?"}${releaseTag} (${reason})`,
        });
      }
      return { ...res, workerName: nextName, taskReleased: releaseRes.released, unlockedCount: releaseRes.unlockedCount || 0 };
    } finally {
      this.setLaunchBusyFn(false);
    }
  }

  async runCycle({ force = false } = {}) {
    if (this.inFlight) return { ok: true, skipped: "in_flight" };
    this.inFlight = true;
    this.lastError = null;
    try {
      this.reloadConfig();
      const nowMs = Date.now();
      this.lastScanAt = new Date(nowMs).toISOString();

      const health = await this.bridge.health();
      this.lastBridgeHealth = health;
      const bridgeReady = Boolean(health?.ok && health?.authorized);

      if (!this.config.enabled) {
        this.store.writeLease(false);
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
      if (bridgeReady) {
        const sb = await this.bridge.listSidebar({ allowScroll: false });
        if (sb?.ok && Array.isArray(sb.entries)) {
          sidebarOk = true;
          sidebarPartial = Boolean(sb.sidebar_partial);
          sidebarEntries = sb.entries;
          this.lastSidebarEntries = sb.entries;
          this.lastSidebarAt = Date.now();
          userInteracting = Boolean(sb.user_interacting);
          keyboardActive = Boolean(sb.keyboard_active);
          idleSeconds = Number(sb.idle_seconds ?? 999);
        } else {
          sidebarErr = sb?.error || "sidebar_read_failed";
        }
      }

      // Load all boards
      const boardList = this.listBoardsFn();
      const loadedBoards = [];
      for (const b of boardList) {
        try {
          const store = await this.openStoreFn(b.swarm, b.project);
          const state = await store.view();
          loadedBoards.push({ meta: b, store, state });
        } catch {
          // skip transient unreadable board
        }
      }

      // Compute cross-board file lock conflicts across all active boards sharing the same project
      const allConflicts = [];
      const seenConflictProjects = new Set();
      for (const { state } of loadedBoards) {
        if (!state || state.finishedAt || !state.project) continue;
        const pNorm = path.resolve(String(state.project));
        if (seenConflictProjects.has(pNorm)) continue;
        seenConflictProjects.add(pNorm);
        const info = collectProjectLocks(loadedBoards, state.project, state.swarm || "default", "");
        for (const c of info.conflicts) {
          allConflicts.push({ project: state.project, ...c });
        }
      }
      this.lastConflicts = allConflicts.slice(0, 12);

      // Auto-prune stale decision cards whose task is no longer in_progress or whose board finished
      this._pruneStaleCards(loadedBoards, sidebarOk ? sidebarEntries : null);

      // Compute global & per-board concurrency slots (including recently launched workers still booting before swarmctl claim)
      const sidebarStreamingCount = sidebarEntries.filter((e) => e.is_in_progress).length;
      let boardInProgressTotal = 0;
      const perBoardActive = {};
      const perBoardPending = {};
      for (const { state } of loadedBoards) {
        if (state.finishedAt) continue;
        const bKey = boardKey(state.project, state.swarm);
        const ops = this.store.readBoardOps(state.project || null, state.swarm || "default");
        const inProgCount = (state.tasks || []).filter((t) => t.status === "in_progress").length;
        const pendingCount = activePendingLaunches(ops, state, nowMs).length;
        boardInProgressTotal += inProgCount + pendingCount;
        perBoardActive[bKey] = inProgCount + pendingCount;
        perBoardPending[bKey] = pendingCount;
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
      // the supervisor. Only foreground window launching (which briefly activates Gemini) requires global idle time.
      const canLaunchForeground = force || (!userInteracting && idleSeconds >= this.config.idleBeforeLaunchSec);
      if (!canLaunchForeground) this._noteForegroundBlocked(idleSeconds);
      else this.foregroundBlockedSince = 0;

      // At most 1 UI mutation per 15s cycle to keep Gemini calm and deterministic
      let acted = false;

      // ---- PHASE A: Interrupted / Stalled in_progress Tasks (0% -> 90%) ----
      for (const { state } of loadedBoards) {
        if (acted || state.finishedAt) continue;
        const proj = state.project || null;
        if (this.ignoreTempProjects && isTempOrDemoProject(proj)) continue;
        const sw = state.swarm || "default";
        if (!this.isBoardManaged(proj, sw)) continue;
        const ops = this.store.readBoardOps(proj, sw);
        const poisonedSet = new Set((ops.poisonedConversations || []).map((x) => x.toLowerCase()));
        const knownWorkers = getKnownWorkers(state);
        const boardHasStreamingChat = sidebarHasStreamingForBoard(sidebarEntries, state, ops, knownWorkers);
        const inProgTasks = (state.tasks || []).filter((t) => t.status === "in_progress" && t.assignee);

        for (const task of inProgTasks) {
          if (acted) break;
          const trackKey = `${boardKey(proj, sw)}#${task.id}@${String(task.assignee).toLowerCase()}`;

          // Board heartbeat guard: if task was claimed or updated within the last 120s, worker is actively alive
          const lastMovedMs = Date.parse(task.progressAt || task.updatedAt || task.claimedAt || "") || 0;
          if (!force && lastMovedMs > 0 && nowMs - lastMovedMs < 120_000) {
            this.stoppedFirstSeen.delete(trackKey);
            this.missingStreaks.delete(trackKey);
            continue;
          }

          let { entry, matchedBy } = matchSidebarForAssignee(sidebarEntries, task.assignee, ops.conversationIdByAgent);

          if (matchedBy === "live_title_rebind" && entry?.id) {
            ops.conversationIdByAgent[task.assignee] = entry.id;
            this.store.writeBoardOps(proj, sw, ops);
            this.store.clearCardsFor({ project: proj, swarm: sw, taskId: task.id });
            this.store.appendTimeline({
              kind: "rebind",
              swarm: sw,
              taskId: task.id,
              summary: `发现 ${task.assignee} 实际在活跃会话「${String(entry.title || "").slice(0, 48)}」运行，已自动纠偏绑定 ID`,
            });
          }

          if (entry) {
            this.missingStreaks.delete(trackKey);
          }

          if (entry?.is_in_progress || entry?.is_flagged) {
            this.stoppedFirstSeen.delete(trackKey);
            continue;
          }

          // Homonym guard: if we only matched an idle older chat by title (not immutable conversationId)
          // while another streaming Gemini window for this same board is actively running, do not misdiagnose the old window!
          if (entry && matchedBy !== "id" && !entry.is_ready && boardHasStreamingChat && !force) {
            continue;
          }

          const caseFile = this.store.readTaskCase(proj, sw, task.id);
          if (!force && caseFile?.lastActionAt && nowMs - caseFile.lastActionAt < this.config.taskCooldownSec * 1000) {
            continue;
          }

          // Pre-fetched inspection snapshot if discovered via fuzzy renamed-blue-dot search
          let preInspected = null;

          // Case A1: Worker entry not found by exact ID/title -> first try smart fuzzy match against top renamed blue-dot chats!
          if (!entry) {
            const effMoved = lastMovedMs || nowMs;
            if (!force && nowMs - effMoved < Math.min(this.config.staleSilenceMinutes, 10) * 60_000) continue;

            const candidates = findRenamedBlueDotCandidates(sidebarEntries, sw, ops.conversationIdByAgent, 2);
            for (const cand of candidates) {
              const candInsp = await this.bridge.inspectChat({
                conversationId: cand.id,
                title: cand.title,
                force,
                returnToPrevious: true,
                allowScroll: false,
              });
              if (!candInsp?.ok) {
                if (candInsp?.busy) return { ok: true, skipped: candInsp.busy };
                continue;
              }
              const userLow = String(candInsp.last_user_message || "").toLowerCase();
              const replyLow = String(candInsp.last_assistant_reply || "").toLowerCase();
              const assigneeLow = String(task.assignee || "").toLowerCase();
              const swLow = String(sw || "").toLowerCase();
              const mentionsAssignee = assigneeLow && (userLow.includes(assigneeLow) || replyLow.includes(assigneeLow));
              const mentionsBoardAndTask = swLow && (userLow.includes(swLow) || replyLow.includes(swLow)) && (userLow.includes(`#${task.id}`) || replyLow.includes(`#${task.id}`) || replyLow.includes(`--task ${task.id}`));
              if (mentionsAssignee || mentionsBoardAndTask) {
                ops.conversationIdByAgent[task.assignee] = cand.id;
                this.store.writeBoardOps(proj, sw, ops);
                entry = cand;
                matchedBy = "id";
                preInspected = candInsp;
                this.store.appendTimeline({
                  kind: "bind",
                  swarm: sw,
                  taskId: task.id,
                  summary: `识别到被 Gemini 自动改名的蓝点会话「${cand.title}」即 ${task.assignee}，已永久绑定 ID`,
                });
                break;
              }
            }
          }

          // Case A2: Still missing from sidebar & silent beyond staleSilenceMinutes -> debounce >= 3 cycles + full-scroll verify before auto-handover or alert!
          if (!entry) {
            if (!force && sidebarPartial) continue;
            const effMoved = lastMovedMs || nowMs;
            if (!force && nowMs - effMoved < this.config.staleSilenceMinutes * 60_000) continue;

            const prevMiss = this.missingStreaks.get(trackKey) || { count: 0, firstAt: nowMs };
            const nextMiss = { count: prevMiss.count + 1, firstAt: prevMiss.firstAt };
            this.missingStreaks.set(trackKey, nextMiss);
            if (!force && nextMiss.count < 3) continue;

            // Final fail-closed check: perform a full-scroll sidebar verification before declaring missing!
            let deepVerifiedMissing = true;
            try {
              const deepSb = await this.bridge.listSidebar({ allowScroll: true });
              if (!deepSb?.ok || !Array.isArray(deepSb.entries)) {
                // Fail-closed: never emit false missing-worker alarms when deep sidebar verification fails/times out
                continue;
              }
              const deepMatch = matchSidebarForAssignee(deepSb.entries, task.assignee, ops.conversationIdByAgent);
              if (deepMatch.entry) {
                deepVerifiedMissing = false;
                this.missingStreaks.delete(trackKey);
                if (deepMatch.matchedBy === "live_title_rebind" && deepMatch.entry.id) {
                  ops.conversationIdByAgent[task.assignee] = deepMatch.entry.id;
                  this.store.writeBoardOps(proj, sw, ops);
                }
              }
            } catch {
              continue;
            }
            if (!deepVerifiedMissing) continue;

            if (canLaunchForeground && !boardHasStreamingChat && (caseFile?.handoverCount || 0) < 1 && globalActive < this.config.maxGlobalWorkers) {
              const ho = await this._launchHandoverWorker({
                project: proj,
                swarm: sw,
                taskId: task.id,
                handoffBrief: `原执行窗口 ${task.assignee} 已失联静默超过 ${Math.round((nowMs - effMoved) / 60_000)} 分钟，Supervisor 已自动将 #${task.id}（${task.title}）退回 todo 并释放旧锁。请认领 #${task.id}，先检查工作区现有进度与测试状态，补齐剩余部分并提交 swarmctl done。`,
                reason: `原窗 ${task.assignee} 失联超时且无在跑会话，自动释放旧锁并换新窗接管`,
                sidebarEntries,
              });
              if (ho.ok) {
                this.store.appendTaskEvent(proj, sw, task, "auto_handover_missing", `失联自动释放并新窗接管: ${ho.workerName}`, {
                  handoverCount: (caseFile?.handoverCount || 0) + 1,
                  lastActionAt: Date.now(),
                });
                acted = true;
                continue;
              }
            }

            const { isNew } = this.store.upsertCard({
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
            if (isNew) {
              this.store.appendTaskEvent(proj, sw, task, "missing_sidebar", "侧边栏未找到对应会话，已生成人工确认卡", {
                lastActionAt: Date.now(),
              });
              this.notifyFn(`Supervisor · ${sw} Worker 失联`, `${task.assignee} (#${task.id}) 在侧边栏未找到且超时静默。`);
            }
            continue;
          }

          // Grace period so we don't interrupt normal turn transitions
          const firstStopped = this.stoppedFirstSeen.get(trackKey) || nowMs;
          this.stoppedFirstSeen.set(trackKey, firstStopped);
          if (!preInspected && !force && nowMs - firstStopped < this.config.stoppedGraceSec * 1000) continue;

          // Inspect live chat via frozen AX Bridge (reuse preInspected if already inspected during fuzzy discovery)
          const insp = preInspected || (await this.bridge.inspectChat({
            conversationId: entry.id,
            title: entry.title,
            force,
            returnToPrevious: true,
            allowScroll: false,
          }));
          if (!insp?.ok) {
            if (insp?.busy) return { ok: true, skipped: insp.busy };
            const errCode = String(insp?.error || "inspect_failed");
            const nextFails = (caseFile?.inspectFailCount || 0) + 1;
            const effMoved = lastMovedMs || nowMs;
            const silentMinutes = Math.round((nowMs - effMoved) / 60_000);
            const curCase = this.store.appendTaskEvent(
              proj,
              sw,
              task,
              "inspect_failed",
              `读取会话失败 (${errCode}, 第 ${nextFails} 次)`,
              {
                inspectFailCount: nextFails,
                lastActionAt: nowMs,
              },
            );
            this.store.appendTimeline({
              kind: "inspect_failed",
              swarm: sw,
              taskId: task.id,
              summary: `检查 ${task.assignee} (#${task.id}) 失败 (${errCode}，第 ${nextFails} 次)`,
            });

            const shouldAutoHandover =
              (nextFails >= 2 || (errCode === "scan_queue_timeout" && silentMinutes >= this.config.staleSilenceMinutes)) &&
              canLaunchForeground &&
              (curCase.handoverCount || 0) < 1 &&
              globalActive < this.config.maxGlobalWorkers;

            if (shouldAutoHandover) {
              const ho = await this._launchHandoverWorker({
                project: proj,
                swarm: sw,
                taskId: task.id,
                handoffBrief: `原执行窗口 ${task.assignee} 已停流（静默约 ${silentMinutes} 分钟）且长对话树导致自动体检超时 (${errCode})，Supervisor 已自动释放旧锁并将 #${task.id}（${task.title}）退回 todo。请认领 #${task.id}，先检查工作区已有代码改动与测试状态，补齐剩余收尾并提交 swarmctl done。`,
                reason: `原窗 ${task.assignee} 停流且体检超时 (${errCode})，自动释放旧锁并换干净新窗接管`,
                sidebarEntries,
              });
              if (ho.ok) {
                this.store.appendTaskEvent(proj, sw, task, "auto_handover_inspect_timeout", `体检超时自动换新窗接管: ${ho.workerName}`, {
                  handoverCount: (curCase.handoverCount || 0) + 1,
                  inspectFailCount: 0,
                  lastActionAt: Date.now(),
                });
                acted = true;
                continue;
              }
            }

            if (nextFails >= 2) {
              const { isNew } = this.store.upsertCard({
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
                this.notifyFn(`Supervisor · ${sw} 会话体检超时`, `${task.assignee} (#${task.id}) 读取失败 (${errCode})，建议换新窗接管。`);
              }
            }
            acted = true;
            continue;
          }
          if (insp.is_streaming) {
            this.stoppedFirstSeen.delete(trackKey);
            this.store.clearCardsFor({ project: proj, swarm: sw, taskId: task.id });
            continue;
          }

          // Successful inspection supersedes any previous inspect_failed timeout escalation card for this task
          const existingCards = this.store.readCards();
          const prunedInspect = existingCards.filter(
            (c) => !(String(c.dedupKey || "").startsWith("inspect_failed:") && boardKey(c.project, c.swarm) === boardKey(proj, sw) && c.taskId === task.id),
          );
          if (prunedInspect.length !== existingCards.length) {
            this.store.writeCards(prunedInspect);
          }

          const composerReadyNow = Boolean((insp.has_composer ?? true) && (insp.composer_draft_empty ?? true));
          const updatedCase = this.store.appendTaskEvent(
            proj,
            sw,
            task,
            "inspected",
            `composer_ready=${composerReadyNow}, streaming=false, unread_dot=${Boolean(entry.is_ready)}, banner=${insp.error_banner || "none"}`,
            {
              inspectFailCount: 0,
              lastChatSummary: String(insp.last_assistant_reply || "").slice(-600),
              lastErrorBanner: String(insp.error_banner || "").slice(0, 140),
            },
          );

          const hard = hardPreFilterChat({
            lastAssistantReply: insp.last_assistant_reply,
            errorBanner: insp.error_banner,
            hardFilter: insp.hard_filter,
          });

          if (hard?.kind === "poisoned_session" || poisonedSet.has(entry.id.toLowerCase()) || poisonedSet.has(entry.title.toLowerCase())) {
            ops.poisonedConversations = [...(ops.poisonedConversations || []), entry.id, entry.title];
            this.store.writeBoardOps(proj, sw, ops);
            const curCase = this.store.appendTaskEvent(proj, sw, task, "poisoned", hard?.reason || "会话已标记不可复用", {
              poisonedConversations: [...(updatedCase.poisonedConversations || []), entry.id],
              lastActionAt: nowMs,
            });
            // 最多自动换 1 次干净新窗（覆盖长上下文压缩误判）；若新窗仍再次触发 POLICY_DECISION_DENY，则转为人工核查具体提示词/文件内容
            if (globalActive < this.config.maxGlobalWorkers && (curCase.handoverCount || 0) < 1) {
              const ho = await this._launchHandoverWorker({
                project: proj,
                swarm: sw,
                taskId: task.id,
                handoffBrief: `原会话 ${task.assignee} 触发单会话工具安全策略误判拦截 (POLICY_DECISION_DENY)，请直接检查 #${task.id}（${task.title}）已有代码进度并完成剩余实现、验证与 swarmctl done。`,
                reason: "原会话触发工具安全策略误判拦截 (POLICY_DECISION_DENY)，换 1 次干净新窗接管",
                sidebarEntries,
              });
              if (ho.ok) {
                this.store.writeTaskCase(proj, sw, task.id, { ...curCase, handoverCount: (curCase.handoverCount || 0) + 1, lastActionAt: nowMs });
                acted = true;
              }
            } else {
              this.store.upsertCard({
                dedupKey: `poisoned:${trackKey}`,
                severity: "error",
                swarm: sw,
                project: proj,
                taskId: task.id,
                assignee: task.assignee,
                conversationId: entry.id,
                title: `${task.assignee} 再次触发工具策略拦截，需人工核查`,
                summary: hard?.reason || "同一任务在新会话再次触发 POLICY_DECISION_DENY，已停止自动换窗。",
                recommendation: "请检查任务提示词或目标文件是否含易误触防注入分类器的指令文本，确认后再手动换新窗或继续。",
                actions: [
                  { id: "handover_new_window", label: "🚀 手动换新窗接管" },
                  { id: "dismiss", label: "忽略" },
                ],
              });
            }
            continue;
          }

          if (hard) {
            const { isNew } = this.store.upsertCard({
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
            this.store.writeTaskCase(proj, sw, task.id, { ...updatedCase, lastActionAt: nowMs });
            if (isNew) this.notifyFn(`Supervisor · ${sw} 需要人工处理`, `${task.assignee}: ${hard.reason}`);
            acted = true;
            continue;
          }

          const isCallbackDropRecovery =
            isSubagentCallbackChannelDrop(`${insp.last_assistant_reply || ""}\n${insp.error_banner || ""}`) &&
            (updatedCase.callbackRecoveryCount || 0) < MAX_CALLBACK_RECOVERIES_PER_TASK;

          // Check resume cap before calling AI: instead of silently parking on a card, hand over to ONE fresh window
          // (release task + locks); only fall back to a human card when that is impossible.
          // Exempt pure subagent-callback channel drops so normal review cycles don't burn abnormal resume budget.
          if (!isCallbackDropRecovery && (updatedCase.resumeCount || 0) >= this.config.maxResumesPerTask) {
            if (canLaunchForeground && globalActive < this.config.maxGlobalWorkers && (updatedCase.handoverCount || 0) < 1) {
              const ho = await this._launchHandoverWorker({
                project: proj,
                swarm: sw,
                taskId: task.id,
                handoffBrief: `原窗口 ${task.assignee} 已续跑 ${updatedCase.resumeCount} 次仍未结单。请认领 #${task.id}（${task.title}），先核验工作区现有改动与测试；已完成则跑最小验证后 swarmctl done，否则补齐剩余部分。`,
                reason: `续跑达上限 ${updatedCase.resumeCount} 次，自动释放并换新窗接管`,
                sidebarEntries,
              });
              if (ho.ok) {
                this.store.appendTaskEvent(proj, sw, task, "handover", `续跑达上限自动换窗: ${ho.workerName}`, {
                  handoverCount: (updatedCase.handoverCount || 0) + 1,
                  lastActionAt: Date.now(),
                });
                this.stoppedFirstSeen.delete(trackKey);
                acted = true;
                continue;
              }
            }
            const { isNew } = this.store.upsertCard({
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
            this.store.writeTaskCase(proj, sw, task.id, { ...updatedCase, lastActionAt: nowMs });
            if (isNew) this.notifyFn(`Supervisor · ${sw} 续跑达上限`, `${task.assignee} (#${task.id}) 已续跑 ${updatedCase.resumeCount} 次，等待确认。`);
            continue;
          }

          // Ask external AI Supervisor (with deterministic fallback + cross-board same-project lock context)
          const verdict = await this.decideInterruptedTask({ state, task, chatSnap: insp, caseFile: updatedCase, loadedBoards });
          const actionDoneAt = Date.now();

          if (verdict.action === "reply_current") {
            const sent = await this.bridge.sendReply({
              conversationId: entry.id,
              title: entry.title,
              text: verdict.reply || "继续",
              force,
              returnToPrevious: true,
            });
            if (sent?.ok) {
              this.store.clearCardsFor({ project: proj, swarm: sw, taskId: task.id });
              const countPatch = verdict.preserveResumeBudget
                ? { callbackRecoveryCount: (updatedCase.callbackRecoveryCount || 0) + 1 }
                : { resumeCount: (updatedCase.resumeCount || 0) + 1 };
              this.store.appendTaskEvent(proj, sw, task, "reply_current", `[${verdict.source}] ${verdict.reason}`, {
                ...countPatch,
                lastActionAt: Date.now(),
              });
              this.store.appendTimeline({
                kind: verdict.preserveResumeBudget ? "callback_recover" : "resume",
                swarm: sw,
                taskId: task.id,
                summary: `[${verdict.source}] ${verdict.preserveResumeBudget ? "恢复通道" : "续跑"} ${task.assignee} (#${task.id}): ${verdict.reason}`,
              });
              this.stoppedFirstSeen.delete(trackKey);
              acted = true;
            } else {
              this.store.appendTaskEvent(proj, sw, task, "reply_failed", `发送失败: ${sent?.error || sent?.note || "unknown"}`, {
                lastActionAt: Date.now(),
              });
            }
          } else if (verdict.action === "handover_new_window") {
            if (canLaunchForeground && globalActive < this.config.maxGlobalWorkers && (updatedCase.handoverCount || 0) < 2) {
              const ho = await this._launchHandoverWorker({
                project: proj,
                swarm: sw,
                taskId: task.id,
                handoffBrief: verdict.handoff_brief || `请接管 #${task.id}（${task.title}）并完成剩余验证后提交 swarmctl done。`,
                reason: verdict.reason,
                sidebarEntries,
              });
              if (ho.ok) {
                this.store.appendTaskEvent(proj, sw, task, "handover", `[${verdict.source}] 新窗 ${ho.workerName}: ${verdict.reason}`, {
                  handoverCount: (updatedCase.handoverCount || 0) + 1,
                  lastActionAt: Date.now(),
                });
                acted = true;
              } else {
                this.store.appendTaskEvent(proj, sw, task, "handover_failed", `开窗失败: ${ho.code || ho.error || "unknown"}`, {
                  lastActionAt: Date.now(),
                });
              }
            } else {
              this.store.appendTaskEvent(proj, sw, task, "handover_deferred", "达到全局并发或换窗上限，暂缓", {
                lastActionAt: actionDoneAt,
              });
            }
          } else if (verdict.action === "defer_wait") {
            // CRITICAL: always record lastActionAt so defer_wait enters taskCooldownSec instead of looping every 15s!
            this.store.appendTaskEvent(proj, sw, task, "defer_wait", `[${verdict.source}] ${verdict.reason}`, {
              lastActionAt: actionDoneAt,
            });
            this.store.appendTimeline({
              kind: "defer",
              swarm: sw,
              taskId: task.id,
              summary: `[${verdict.source}] 暂缓观察 ${task.assignee} (#${task.id}): ${verdict.reason}`,
            });
            acted = true;
          } else if (verdict.action === "mark_done_and_clear") {
            // Business closure for zombie in_progress tasks where worker claimed done/idle but forgot `swarmctl done`:
            // stage 1: send the done-or-continue nudge (repeatable whenever the board moved since the last nudge);
            // stage 2 (still zombie, zero board movement since nudge): release + fresh-window verification automatically;
            // only when no window can be launched does it fall back to a human card.
            const lastNudgeAt = Number(updatedCase.lastNudgeAt || 0);
            const movedSinceNudge = lastNudgeAt > 0 && lastMovedMs > lastNudgeAt;
            const nudges = movedSinceNudge ? 0 : Number(updatedCase.nudgeCount || 0);
            if (nudges < 1) {
              const nudgeText = buildDoneOrContinueNudge(task.id);
              const nudged = await this.bridge.sendReply({
                conversationId: entry.id,
                title: entry.title,
                text: nudgeText,
                force,
                returnToPrevious: true,
              });
              if (nudged?.ok) {
                this.store.appendTaskEvent(proj, sw, task, "nudge_done", `催单补提交 swarmctl done: ${verdict.reason}`, {
                  nudgeCount: nudges + 1,
                  lastNudgeAt: Date.now(),
                  lastActionAt: Date.now(),
                });
                this.store.clearCardsFor({ project: proj, swarm: sw, taskId: task.id });
                this.stoppedFirstSeen.delete(trackKey);
                this.store.appendTimeline({
                  kind: "nudge",
                  swarm: sw,
                  taskId: task.id,
                  summary: `对话已休眠但看板未结单，已向 ${task.assignee} (#${task.id}) 发送补跑 swarmctl done 催单`,
                });
                acted = true;
              } else {
                const { card, isNew } = this.store.upsertCard({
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
                this.store.appendTaskEvent(proj, sw, task, "zombie_escalated", verdict.reason, {
                  nudgeCount: nudges + 1,
                  escalatedCardId: card.id,
                  lastActionAt: Date.now(),
                });
                if (isNew) this.notifyFn(`Supervisor · ${sw} 未结单提醒`, card.title);
                acted = true;
              }
            } else {
              if (canLaunchForeground && globalActive < this.config.maxGlobalWorkers && (updatedCase.handoverCount || 0) < 1) {
                const ho = await this._launchHandoverWorker({
                  project: proj,
                  swarm: sw,
                  taskId: task.id,
                  handoffBrief: `原窗口 ${task.assignee} 已停止且催单后仍未提交 swarmctl done。请认领 #${task.id}（${task.title}），核验工作区现有改动与测试；已完成则跑最小验证后直接 swarmctl done，否则补齐剩余部分。`,
                  reason: "催单后仍未结单，自动释放并开新窗核验收口",
                  sidebarEntries,
                });
                if (ho.ok) {
                  this.store.appendTaskEvent(proj, sw, task, "handover", `催单无果自动换窗核验: ${ho.workerName}`, {
                    handoverCount: (updatedCase.handoverCount || 0) + 1,
                    lastActionAt: Date.now(),
                  });
                  this.stoppedFirstSeen.delete(trackKey);
                  acted = true;
                  continue;
                }
              }
              const { card, isNew } = this.store.upsertCard({
                dedupKey: `zombie:${trackKey}`,
                severity: "warn",
                swarm: sw,
                project: proj,
                taskId: task.id,
                assignee: task.assignee,
                conversationId: entry.id,
                title: `${task.assignee} (#${task.id}) 催单后仍未提交 swarmctl done`,
                summary: `已催单提醒提交结单，但看板 #${task.id} 仍停留在 in_progress（${verdict.reason}）。`,
                recommendation: "建议点击下方按钮自动释放旧锁并开干净新窗核验收口。",
                actions: [
                  { id: "handover_new_window", label: "🚀 释放并开新窗核验" },
                  { id: "dismiss", label: "忽略" },
                ],
              });
              this.store.appendTaskEvent(proj, sw, task, "zombie_escalated", verdict.reason, {
                escalatedCardId: card.id,
                lastActionAt: actionDoneAt,
              });
              if (isNew) this.notifyFn(`Supervisor · ${sw} 待核验收口`, card.title);
              acted = true;
            }
          } else if (verdict.action === "escalate_human") {
            const { card, isNew } = this.store.upsertCard({
              dedupKey: `ai:${trackKey}`,
              severity: "warn",
              swarm: sw,
              project: proj,
              taskId: task.id,
              assignee: task.assignee,
              conversationId: entry.id,
              title: verdict.card_title || `${task.assignee} (#${task.id}) 需要确认`,
              summary: verdict.card_summary || verdict.reason,
              recommendation: verdict.recommendation || "查看原因后可一键续跑或换新窗接管。",
              actions: [
                { id: "reply_continue", label: "▶ 发「继续」" },
                { id: "handover_new_window", label: "🚀 换新窗接管" },
                { id: "dismiss", label: "忽略" },
              ],
            });
            this.store.appendTaskEvent(proj, sw, task, "escalate_human", verdict.reason, {
              escalatedCardId: card.id,
              lastActionAt: actionDoneAt,
            });
            if (isNew) {
              this.store.appendTimeline({ kind: "escalate", swarm: sw, taskId: task.id, summary: `上报人类：${card.title}` });
              this.notifyFn(`Supervisor · ${sw} 待确认`, card.title);
            }
            acted = true;
          }
        }
      }

      // ---- PHASE B: Wave Relay (RUNNABLE > 0 on active, recently-updated, non-demo started boards) ----
      if (!acted && canLaunchForeground && globalActive < this.config.maxGlobalWorkers) {
        for (const { store, state } of loadedBoards) {
          if (acted || state.finishedAt) continue;
          const proj = state.project || null;
          const sw = state.swarm || "default";
          if (!this.isBoardManaged(proj, sw)) continue;
          const elig = isEligibleAutoBoard(state, {
            nowMs,
            maxBoardAgeHours: 6,
            ignoreTempProjects: this.ignoreTempProjects,
          });
          if (!elig.ok) continue; // NEVER auto-launch unstarted, stale (>6h), or /tmp demo boards

          const bKey = boardKey(proj, sw);
          const pendingCount = perBoardPending[bKey] || 0;
          const ops = this.store.readBoardOps(proj, sw);

          // Collect runnable worker todo tasks (deps all done, not manager-only).
          // First, auto-requeue false-blocked step-cap / policy-deny checkpoint handoffs ONCE per task
          // so clean fresh windows can pick them up immediately instead of stalling downstream waves.
          const allTasks = state.tasks || [];
          if (typeof store?.update === "function") {
            const lockedTaskIds = new Set(Object.values(state.locks || {}).map((l) => l?.taskId).filter(Boolean));
            const requeueCandidates = allTasks.filter((t) => {
              if (t.status !== "blocked") return false;
              if (lockedTaskIds.has(t.id)) return false;
              if (!isStepCapHandoffBlocked(t)) return false;
              const cf = this.store.readTaskCase(proj, sw, t.id);
              if ((cf?.blockedRequeueCount || 0) >= 1) return false;
              return (t.dependsOn || []).every((id) => allTasks.find((x) => x.id === id)?.status === "done");
            });
            if (requeueCandidates.length > 0) {
              const requeued = [];
              await store.update((st) => {
                const nowIso = new Date().toISOString();
                const liveLocked = new Set(Object.values(st.locks || {}).map((l) => l?.taskId).filter(Boolean));
                for (const cand of requeueCandidates) {
                  const target = (st.tasks || []).find((x) => x.id === cand.id);
                  if (!target || target.status !== "blocked" || liveLocked.has(target.id)) continue;
                  const prev = target.assignee || "previous-worker";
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
                const prevCase = this.store.readTaskCase(proj, sw, rq.id);
                this.store.appendTaskEvent(proj, sw, rq.task, "auto_requeue_step_cap", `原窗 ${rq.prev} 步数触顶误标 blocked，已自动回退 todo 交由新窗接力`, {
                  blockedRequeueCount: (prevCase?.blockedRequeueCount || 0) + 1,
                  lastActionAt: Date.now(),
                });
                this.store.clearCardsFor({ project: proj, swarm: sw, taskId: rq.id });
                this.store.appendTimeline({
                  kind: "requeue_step_cap",
                  swarm: sw,
                  taskId: rq.id,
                  summary: `识别到 #${rq.id} 仅为 120 步/策略拦截检查点交接（误标 blocked），已自动回退 todo 准备新窗接力`,
                });
              }
            }
          }
          const runnableTodoTasks = allTasks.filter((t) => {
            if (t.status !== "todo") return false;
            const a = String(t.assignee || "").trim().toLowerCase();
            if (a === "manager") return false;
            return (t.dependsOn || []).every((id) => allTasks.find((x) => x.id === id)?.status === "done");
          });
          if (!runnableTodoTasks.length) continue;

          // Prevent respawn storms when a Wave-2 todo task was pre-assigned to a retired/offline Wave-1 worker:
          // swarmctl claim refuses tasks assigned to another agent, so release stale pre-assignments BEFORE spawning a fresh window.
          let claimableByFresh = runnableTodoTasks.filter((t) => !t.assignee).length;
          if (claimableByFresh === 0 && typeof store?.update === "function") {
            const staleTaskIds = [];
            for (const t of runnableTodoTasks) {
              const oldAssignee = String(t.assignee || "").trim();
              if (!oldAssignee) continue;
              const holdsInProgress = allTasks.some((x) => x.status === "in_progress" && x.assignee === oldAssignee);
              if (holdsInProgress) continue;
              const { entry: assigneeEntry } = matchSidebarForAssignee(sidebarEntries, oldAssignee, ops.conversationIdByAgent);
              if (assigneeEntry?.is_in_progress || assigneeEntry?.is_flagged) continue;
              const ag = state.agents?.[oldAssignee];
              const lastSeenMs = Date.parse(ag?.lastSeen || "") || 0;
              const isStaleOrOffline = !ag || ag.status === "offline" || force || (lastSeenMs > 0 && nowMs - lastSeenMs >= 120_000);
              if (isStaleOrOffline) staleTaskIds.push(t.id);
            }
            if (staleTaskIds.length > 0) {
              const releasedList = [];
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
                  releasedList.push(`#${target.id}(原 ${prev})`);
                }
              });
              if (releasedList.length > 0) {
                claimableByFresh += releasedList.length;
                this.store.appendTimeline({
                  kind: "unassign_stale_todo",
                  swarm: sw,
                  summary: `已自动解除离线预指派 ${releasedList.join("、")}，避免新窗空转 [SWARM_IDLE]`,
                });
              }
            }
          }

          const effectiveRunnable = Math.max(0, claimableByFresh - pendingCount);
          if (effectiveRunnable <= 0) continue; // Either assigned to an active worker, or recently launched worker is on its way!

          const boardActive = perBoardActive[bKey] || 0;
          if (boardActive >= this.config.maxPerBoardWorkers) continue;

          const boardRespawnCap = effectiveBoardRespawnCap(state, this.config.maxRespawnsPerBoard);
          if ((ops.respawnCount || 0) >= boardRespawnCap) {
            this.store.upsertCard({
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
          if (!force && ops.lastRespawnAt && Date.now() - ops.lastRespawnAt < this.config.respawnCooldownSec * 1000) continue;

          const recent = [...readRecentReservations(proj, sw), ...(ops.spawnedNames || [])];
          const nextName = nextFreshWorkerName(state, { role: "worker", swarm: sw, reservedNames: recent, sidebarEntries });

          this.setLaunchBusyFn(true);
          try {
            const res = await this.launchFn({
              workers: [{ name: nextName, role: "worker", mode: "cli" }],
              project: proj,
              swarm: sw,
              mode: "cli",
              autoSend: true,
              autoRename: false,
              returnToPreviousChat: true,
              requireReview: isReviewRequired(state),
            });
            const doneAt = Date.now();
            if (res.ok) {
              const convId = res.results?.[0]?.conversationId || null;
              ops.respawnCount = (ops.respawnCount || 0) + 1;
              ops.lastRespawnAt = doneAt;
              ops.idleSince = null;
              ops.spawnedNames = [...(ops.spawnedNames || []), nextName];
              if (convId) ops.conversationIdByAgent[nextName] = convId;
              ops.pendingLaunches = [...(ops.pendingLaunches || []), { name: nextName, at: doneAt, conversationId: convId, role: "worker" }];
              this.store.writeBoardOps(proj, sw, ops);
              recordRecentReservations(proj, sw, [nextName]);
              this.store.appendTimeline({
                kind: "wave_relay",
                swarm: sw,
                summary: `新波次已解锁 (${effectiveRunnable} 项待领)，自动开干净新窗「${nextName}」接力`,
              });
              acted = true;
            } else if (res.code === "USER_KEYBOARD_ACTIVE") {
              // Polite defer when keyboard is active; do not burn respawn cooldown or log failure.
              this._noteSkip("user_keyboard_active");
            } else {
              ops.lastRespawnAt = doneAt;
              this.store.writeBoardOps(proj, sw, ops);
              this.store.appendTimeline({
                kind: "warn",
                swarm: sw,
                summary: `自动开窗「${nextName}」失败 (${res.code || "FAILED"})，进入冷却`,
              });
            }
          } finally {
            this.setLaunchBusyFn(false);
          }
        }
      }

      // ---- PHASE C: 90% -> 100% Manager / Reviewer Closeout Auto-Wakeup ----
      if (!acted && globalActive < this.config.maxGlobalWorkers) {
        for (const { state } of loadedBoards) {
          if (acted || state.finishedAt) continue;
          const proj = state.project || null;
          const sw = state.swarm || "default";
          if (!this.isBoardManaged(proj, sw)) continue;
          const ops = this.store.readBoardOps(proj, sw);
          const projectBoards = loadedBoards
            .map((b) => b.state)
            .filter((s) => s && (s.project || null) === proj)
            .map((s) => ({ swarm: s.swarm || "default", finished: Boolean(s.finishedAt) }));
          const wakeFp = closeoutContextFingerprint(state, projectBoards);
          // Re-arm the manager wakeup budget whenever the board's situation materially changed since the last wakeup
          // (task statuses moved, or a peer board in the same project finished). A cap reached while waiting on another
          // board must not leave this board stranded forever once that board completes.
          if ((ops.managerWakeups || 0) >= this.config.maxManagerWakeupsPerBoard && ops.wakeFingerprint && ops.wakeFingerprint !== wakeFp) {
            ops.managerWakeups = 0;
            ops.managerCapEscalated = false;
            ops.lastManagerWakeAt = 0;
            ops.managerWakeFailCount = 0;
            ops.idleSince = null;
            ops.wakeFingerprint = wakeFp;
            this.store.writeBoardOps(proj, sw, ops);
            this.store.clearCardsFor({ project: proj, swarm: sw });
            this.store.appendTimeline({
              kind: "rearm_manager",
              swarm: sw,
              summary: "看板局面已变化（任务状态变动或同项目前置看板已结项），已重置终验 Manager 唤醒额度",
            });
          } else if (!ops.wakeFingerprint && (ops.managerWakeups || 0) > 0) {
            ops.wakeFingerprint = wakeFp;
            this.store.writeBoardOps(proj, sw, ops);
          }

          const check = evaluateCloseoutReadiness(state, {
            sidebarEntries,
            ops,
            nowMs,
            projectBoards,
            managerIdleWaitSec: force ? 0 : this.config.managerIdleWaitSec,
            managerWakeupCooldownSec: this.config.managerWakeupCooldownSec,
            maxManagerWakeupsPerBoard: this.config.maxManagerWakeupsPerBoard,
            ignoreTempProjects: this.ignoreTempProjects,
          });

          if (check.shouldMarkIdle && !ops.idleSince) {
            ops.idleSince = nowMs;
            this.store.writeBoardOps(proj, sw, ops);
          } else if (check.reason === "tasks_in_progress" || check.reason === "sidebar_agent_streaming") {
            if (ops.idleSince) {
              ops.idleSince = null;
              this.store.writeBoardOps(proj, sw, ops);
            }
          } else if (check.capReached && !ops.managerCapEscalated) {
            ops.managerCapEscalated = true;
            this.store.writeBoardOps(proj, sw, ops);
            this.store.upsertCard({
              dedupKey: `mgrcap:${boardKey(proj, sw)}`,
              severity: "warn",
              swarm: sw,
              project: proj,
              title: `看板「${sw}」终验 Manager 已达 ${this.config.maxManagerWakeupsPerBoard} 次上限`,
              summary: `${check.triggerReason}。为防反复拉起消耗额度，已暂停自动唤醒。`,
              recommendation: "请检查最后收尾状态，或点击下方按钮再手动唤醒一次终验 Manager。",
              actions: [
                { id: "wake_manager", label: "👑 再唤醒终验 Manager" },
                { id: "dismiss", label: "忽略" },
              ],
            });
            this.notifyFn(`Supervisor · ${sw} 待终验确认`, "终验 Manager 唤醒达上限，请前往 Dashboard 核查。");
          } else if (check.ready && canLaunchForeground) {
            const wake = await this.wakeManagerForBoard(proj, sw, { force: false, customReason: check.triggerReason });
            if (wake.ok) {
              const opsAfter = this.store.readBoardOps(proj, sw);
              opsAfter.wakeFingerprint = wakeFp;
              this.store.writeBoardOps(proj, sw, opsAfter);
              acted = true;
            }
          }
        }
      }

      // Note: Automatic cosmetic blue-dot clicking on finished conversations is intentionally disabled;
      // only genuinely interrupted in_progress tasks (Phase A) switch sidebar conversations.

      this._buildBoardSummaries(loadedBoards, sidebarEntries, nowMs);
      return { ok: true, acted, globalActive };
    } catch (err) {
      this.lastError = err?.message || String(err);
      return { ok: false, error: this.lastError };
    } finally {
      this.inFlight = false;
    }
  }

  _pruneStaleCards(loadedBoards, sidebarEntries) {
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
        if (!task || task.status !== "in_progress") return false;
        // If another fresh worker has already taken over this task, auto-clear the old assignee's stale card!
        if (c.assignee && task.assignee && String(task.assignee).toLowerCase() !== String(c.assignee).toLowerCase()) {
          return false;
        }
      }
      if (sidebarEntries && c.assignee) {
        const keyStr = String(c.dedupKey || "");
        if (keyStr.startsWith("missing:") || keyStr.startsWith("inspect_failed:")) {
          const ops = this.store.readBoardOps(c.project || null, c.swarm);
          const { entry } = matchSidebarForAssignee(sidebarEntries, c.assignee, ops.conversationIdByAgent);
          if (keyStr.startsWith("missing:") && entry) return false;
          if (keyStr.startsWith("inspect_failed:") && (entry?.is_in_progress || entry?.is_flagged)) return false;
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
    this._buildBoardSummaries(loadedBoards, sidebarEntries, Date.now());
  }

  _buildBoardSummaries(loadedBoards, sidebarEntries, nowMs) {
    this.lastBoardStates = loadedBoards.map(({ meta, state }) => {
      const proj = state.project || meta.project || null;
      const sw = state.swarm || meta.swarm;
      const live = (state.tasks || []).filter((t) => t.status !== "cancelled");
      const done = live.filter((t) => t.status === "done").length;
      const inProgress = live.filter((t) => t.status === "in_progress").length;
      const review = live.filter((t) => t.status === "review").length;
      const blocked = live.filter((t) => t.status === "blocked").length;
      const runnable = countWorkerRunnable(state);
      const ops = this.store.readBoardOps(proj, sw);
      const managed = this.isBoardManaged(proj, sw);
      const sidebarFresh = Array.isArray(sidebarEntries) && sidebarEntries.length > 0 && Boolean(this.lastBridgeHealth?.ok && this.lastBridgeHealth?.authorized);
      const runtime = classifyBoardInProgressTasks(state, { sidebarEntries, sidebarFresh, ops, nowMs });
      const projectBoards = loadedBoards
        .map((b) => b.state)
        .filter((s) => s && (s.project || null) === proj)
        .map((s) => ({ swarm: s.swarm || "default", finished: Boolean(s.finishedAt) }));
      const closeout = evaluateCloseoutReadiness(state, {
        sidebarEntries,
        ops,
        nowMs,
        projectBoards,
        managerIdleWaitSec: this.config.managerIdleWaitSec,
        managerWakeupCooldownSec: this.config.managerWakeupCooldownSec,
        maxManagerWakeupsPerBoard: this.config.maxManagerWakeupsPerBoard,
        ignoreTempProjects: this.ignoreTempProjects,
      });
      return {
        swarm: sw,
        project: proj,
        label: meta.label || sw,
        managed,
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
