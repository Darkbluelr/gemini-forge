// Swarm AI Supervisor (0% -> 100% Unattended Operations & Continuity Coordinator)
//
// Thin backward-compatible re-export facade over modular ./supervisor/* ES modules.

export {
  DEFAULT_AX_CONFIG_PATH,
  DEFAULT_BRIDGE_URL,
  MAX_CASE_BYTES,
  MAX_CONSECUTIVE_DEFERS_PER_TASK,
  MAX_REPLY_LEN,
  resolveDefaultAxConfigPath,
} from "./supervisor/constants.js";

export {
  loadSupervisorConfig,
  saveSupervisorOverride,
} from "./supervisor/config.js";

export {
  SupervisorCaseStore,
  boardKey,
  compactCaseFile,
  sanitizeKey,
} from "./supervisor/case_store.js";

export {
  AxBridgeClient,
} from "./supervisor/ax_client.js";

export {
  buildDeterministicCloseoutBriefing,
  buildRelayChatBody,
  callRelayLlm,
  extractAssistantTextFromOpenAI,
  extractJsonObjectFromLlm,
  resolveChatCompletionsUrl,
} from "./supervisor/llm_client.js";

export {
  findRenamedBlueDotCandidates,
  matchSidebarForAssignee,
  sidebarTitleMatchesBoard,
  textMentionsTaskId,
} from "./supervisor/sidebar_matcher.js";

export {
  activePendingLaunches,
  blockedWaitingOnPeerBoards,
  classifyBoardInProgressTasks,
  closeoutContextFingerprint,
  collectProjectLocks,
  countGlobalActiveWorkers,
  countWorkerRunnable,
  effectiveBoardRespawnCap,
  evaluateCloseoutReadiness,
  getKnownWorkers,
  isEligibleAutoBoard,
  isTempOrDemoProject,
  lastBoardActivityMs,
  nextFreshWorkerName,
  readGitBrief,
} from "./supervisor/board_policy.js";

export {
  buildCallbackRecoveryReply,
  buildDoneOrContinueNudge,
  buildHandoverFocusBrief,
  deterministicTaskFallback,
  extractStructuredHandoff,
  hardPreFilterChat,
  isCheckpointHandoverTask,
  isStepCapHandoffBlocked,
  isSubagentCallbackChannelDrop,
  looksLikeFinalReport,
  parseSupervisorPrescription,
  sanitizeReplyText,
} from "./supervisor/task_diagnostics.js";

export {
  SwarmSupervisor,
} from "./supervisor/coordinator.js";
