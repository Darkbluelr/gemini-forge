// Supervisor configuration loading, normalization, and override persistence.

import path from "node:path";
import { swarmHome } from "../store.js";
import { DEFAULT_AX_CONFIG_PATH, DEFAULT_BRIDGE_URL } from "./constants.js";
import { atomicWriteJson, readJsonSafe } from "./case_store.js";
import { resolveChatCompletionsUrl } from "./llm_client.js";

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
  if (cur.llm && typeof cur.llm === "object" && patch?.llm && typeof patch.llm === "object") {
    next.llm = { ...cur.llm, ...patch.llm };
  }
  atomicWriteJson(supervisorConfigPath, next);
  return next;
}
