// Focused unit & regression tests for modular Swarm AI Supervisor components:
// constants.js, config.js, llm_client.js, sidebar_matcher.js, board_policy.js, task_diagnostics.js.

import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

import {
  DANGEROUS_REPLY_TOKENS,
  DEFAULT_AX_CONFIG_PATH,
  DEFAULT_BRIDGE_URL,
  MAX_CALLBACK_RECOVERIES_PER_TASK,
  MAX_CASE_BYTES,
  MAX_CONSECUTIVE_DEFERS_PER_TASK,
  MAX_REPLY_LEN,
  resolveDefaultAxConfigPath,
} from "../src/supervisor/constants.js";
import { loadSupervisorConfig, saveSupervisorOverride } from "../src/supervisor/config.js";
import { buildRelayChatBody } from "../src/supervisor/llm_client.js";
import {
  extractBoardTitleTokens,
  findRenamedBlueDotCandidates,
  matchSidebarForAssignee,
  sidebarTitleMatchesBoard,
  textMentionsTaskId,
} from "../src/supervisor/sidebar_matcher.js";
import {
  activePendingLaunches,
  countGlobalActiveWorkers,
  countWorkerRunnable,
  evaluateCloseoutReadiness,
  inspectBoardPendingWorkers,
  nextFreshWorkerName,
} from "../src/supervisor/board_policy.js";
import {
  buildCallbackRecoveryReply,
  buildHandoverFocusBrief,
  decideInterruptedTask,
  deterministicTaskFallback,
  extractStructuredHandoff,
  hardPreFilterChat,
  isCheckpointHandoverTask,
  isSubagentCallbackChannelDrop,
} from "../src/supervisor/task_diagnostics.js";

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-supervisor-mod-test-"));

try {
  // ---------------------------------------------------------------------------
  // 1. constants.js: all existing exports + MAX_CONSECUTIVE_DEFERS_PER_TASK
  // ---------------------------------------------------------------------------
  {
    assert.equal(typeof DEFAULT_BRIDGE_URL, "string");
    assert.equal(typeof DEFAULT_AX_CONFIG_PATH, "string");
    assert.equal(MAX_CASE_BYTES, 2500);
    assert.equal(MAX_REPLY_LEN, 500);
    assert.equal(MAX_CALLBACK_RECOVERIES_PER_TASK, 6);
    assert.equal(MAX_CONSECUTIVE_DEFERS_PER_TASK, 3);
    assert.ok(Array.isArray(DANGEROUS_REPLY_TOKENS) && DANGEROUS_REPLY_TOKENS.length > 0);
  }

  // ---------------------------------------------------------------------------
  // 2. llm_client.js: max_completion_tokens for o1/o3/o4/gpt-5/gpt-6 models
  // ---------------------------------------------------------------------------
  {
    for (const model of ["o1", "o1-mini", "o3", "o3-mini", "o4-mini", "gpt-5", "gpt-5-mini", "gpt-6.2-sol", "openai/o3-mini"]) {
      const body = buildRelayChatBody({ model, reasoningEffort: "low" }, [{ role: "user", content: "hi" }], 360);
      assert.equal(body.max_completion_tokens, 1000, `${model} must send max_completion_tokens`);
      assert.equal("max_tokens" in body, false, `${model} must NOT send legacy max_tokens`);
      assert.equal("temperature" in body, false, `${model} must NOT send temperature`);
      assert.equal(body.reasoning_effort, "low");
    }

    const body4o = buildRelayChatBody({ model: "gpt-4o-mini" }, [{ role: "user", content: "hi" }], 420);
    assert.equal(body4o.max_tokens, 420);
    assert.equal("max_completion_tokens" in body4o, false);
    assert.equal(body4o.temperature, 0.15);
  }

  // ---------------------------------------------------------------------------
  // 3. config.js: saveSupervisorOverride preserves partial llm override fields
  // ---------------------------------------------------------------------------
  {
    const cfgPath = path.join(tmpDir, "supervisor-config.json");
    saveSupervisorOverride(
      { enabled: true, llm: { enabled: true, baseUrl: "https://relay.example.com/v1", apiKey: "sk-1", model: "o3-mini" } },
      cfgPath,
    );
    saveSupervisorOverride({ llm: { enabled: false } }, cfgPath);
    const loaded = loadSupervisorConfig({ axConfigPath: path.join(tmpDir, "no-ax.json"), supervisorConfigPath: cfgPath });
    assert.equal(loaded.llm.enabled, false);
    assert.equal(loaded.llm.configured, true);
    assert.equal(loaded.llm.model, "o3-mini");
  }

  // ---------------------------------------------------------------------------
  // 4. sidebar_matcher.js: P0-3 prefix collision, offscreen mappedId, bound-to-other, P1-7 role guard, P0-4 renamed & #1 vs #10
  // ---------------------------------------------------------------------------
  {
    // P0-3a: Prefix collision — alpha-w1 must NEVER match alpha-w10 or alpha-w11 (and vice versa)
    const mW1vsW10 = matchSidebarForAssignee(
      [
        { id: "c10", title: "alpha-w10", is_in_progress: false, is_ready: true },
        { id: "c11", title: "alpha-w11", is_in_progress: false, is_ready: true },
        { id: "c1a", title: "alpha-w1a", is_in_progress: false, is_ready: true },
      ],
      "alpha-w1",
      {},
    );
    assert.equal(mW1vsW10.entry, null, "alpha-w1 must NEVER match alpha-w10/w11/w1a");
    assert.equal(mW1vsW10.matchType, "none");
    assert.equal(mW1vsW10.offscreenMappedId, null);

    const mW10vsW1 = matchSidebarForAssignee(
      [{ id: "c1", title: "alpha-w1", is_in_progress: false, is_ready: true }],
      "alpha-w10",
      {},
    );
    assert.equal(mW10vsW1.entry, null, "alpha-w10 must NEVER prefix-match alpha-w1");

    const mW1vsBoard = matchSidebarForAssignee(
      [{ id: "c0", title: "alpha", is_in_progress: false, is_ready: true }],
      "alpha-w1",
      {},
    );
    assert.equal(mW1vsBoard.entry, null, "alpha-w1 must NEVER prefix-match bare board name alpha");

    const mW1Boundary = matchSidebarForAssignee(
      [{ id: "c1_ext", title: "alpha-w1-extra", is_in_progress: false, is_ready: true }],
      "alpha-w1",
      {},
    );
    assert.equal(mW1Boundary.entry?.id, "c1_ext", "non-alphanumeric boundary after prefix is valid");
    assert.equal(mW1Boundary.matchType, "prefix");

    // P0-3b: Offscreen mappedId MUST NOT fall through to idle title/mention/prefix match
    const mOffscreen = matchSidebarForAssignee(
      [
        { id: "c_wrong_idle", title: "alpha-w1", is_in_progress: false, is_ready: true },
        { id: "c_wrong_w10", title: "alpha-w10", is_in_progress: true },
      ],
      "alpha-w1",
      { "alpha-w1": "c_real_offscreen" },
    );
    assert.equal(mOffscreen.entry, null, "offscreen mappedId must NOT fall through to another chat");
    assert.equal(mOffscreen.matchType, "mapped_id_offscreen");
    assert.equal(mOffscreen.matchedBy, "mapped_id_offscreen");
    assert.equal(mOffscreen.offscreenMappedId, "c_real_offscreen");

    // P0-3c: Exclude entries bound in conversationIdByAgent to a DIFFERENT agent
    const mBoundOther = matchSidebarForAssignee(
      [
        { id: "c_w2_owned", title: "接管 alpha-w1 的任务", is_in_progress: true },
        { id: "c_w2_exact", title: "alpha-w1", is_in_progress: false, is_ready: true },
      ],
      "alpha-w1",
      {
        "alpha-w2": "c_w2_owned",
        "alpha-w3": "c_w2_exact",
      },
    );
    assert.equal(mBoundOther.entry, null, "entries bound to other agents must be excluded from all fallback matching");

    // P1-7: live_title_rebind & title/mention MUST NOT hijack Manager / Closeout / Reviewer chats for a worker -wN
    const roleMismatchEntries = [
      { id: "c_mgr", title: "alpha-mgr-1 核查 alpha-w1", is_in_progress: true },
      { id: "c_close", title: "收官验收 alpha-w1 改动", is_in_progress: true },
      { id: "c_rev", title: "独立代码审查：alpha-w1", is_in_progress: true },
      { id: "c_mgr_en", title: "Manager closeout for alpha-w1", is_in_progress: false, is_ready: true },
      { id: "c_rev_id", title: "alpha-rev1 checking alpha-w1", is_in_progress: false, is_ready: true },
    ];
    const mNoHijack = matchSidebarForAssignee(roleMismatchEntries, "alpha-w1", {});
    assert.equal(mNoHijack.entry, null, "worker must NEVER hijack Manager/Closeout/Reviewer chats by title/mention");

    // Exact conversationId match STILL works even if Gemini renamed the chat title with "审查"
    const mExactIdStillWorks = matchSidebarForAssignee(
      [{ id: "c_w1_pinned", title: "alpha-w1 代码审查修复", is_in_progress: false, is_ready: true }],
      "alpha-w1",
      { "alpha-w1": "c_w1_pinned" },
    );
    assert.equal(mExactIdStillWorks.entry?.id, "c_w1_pinned");
    assert.equal(mExactIdStillWorks.matchType, "id");

    // Swarm whose own name contains "收官" must NOT block its own worker matching itself
    const mSelfSwarm = matchSidebarForAssignee(
      [{ id: "c_03w1", title: "03_波次编排与清退收官-w1", is_in_progress: false, is_ready: true }],
      "03_波次编排与清退收官-w1",
      {},
    );
    assert.equal(mSelfSwarm.entry?.id, "c_03w1");
    assert.equal(mSelfSwarm.matchType, "title");

    // P0-4a: findRenamedBlueDotCandidates scans up to 60 entries (not capped at 18), defaults maxCandidates=6,
    // supports opts.includeStopped prioritizing is_ready first, and skips bound IDs
    const deepEntries = Array.from({ length: 45 }, (_, i) => ({
      id: `noise-${i}`,
      title: `无关对话 ${i}`,
      is_in_progress: false,
      is_ready: true,
      is_flagged: false,
    }));
    deepEntries.push(
      { id: "bound_old", title: "AlphaApp 路由优化", is_in_progress: false, is_ready: true, is_flagged: false },
      { id: "stopped_early", title: "AlphaApp 状态机排查", is_in_progress: false, is_ready: false, is_flagged: false },
      { id: "ready_deep", title: "AlphaApp 架构校验", is_in_progress: false, is_ready: true, is_flagged: false },
      { id: "streaming_skip", title: "AlphaApp 正在跑", is_in_progress: true, is_ready: false, is_flagged: false },
    );

    const readyOnly = findRenamedBlueDotCandidates(deepEntries, "AlphaApp", { "alphaapp-w9": "bound_old" });
    assert.deepEqual(readyOnly.map((e) => e.id), ["ready_deep"], "must scan past index 18 and skip bound/stopped entries by default");

    const withStopped = findRenamedBlueDotCandidates(
      deepEntries,
      "AlphaApp",
      { "alphaapp-w9": "bound_old" },
      6,
      { includeStopped: true },
    );
    assert.deepEqual(
      withStopped.map((e) => e.id),
      ["ready_deep", "stopped_early"],
      "includeStopped=true must return is_ready first, then stopped non-streaming chats",
    );

    // P0-4b: Strict digit boundaries for task number matching (#1 vs #10/#11, T01 vs T10)
    assert.equal(textMentionsTaskId("AlphaApp #1 修复", 1), true);
    assert.equal(textMentionsTaskId("AlphaApp #01 修复", 1), true);
    assert.equal(textMentionsTaskId("AlphaApp T01 修复", 1), true);
    assert.equal(textMentionsTaskId("AlphaApp T1 修复", 1), true);
    assert.equal(textMentionsTaskId("swarmctl done --task 1 --summary ok", 1), true);
    assert.equal(textMentionsTaskId("AlphaApp #10 修复", 1), false, "#1 must NEVER match #10");
    assert.equal(textMentionsTaskId("AlphaApp #11 修复", 1), false, "#1 must NEVER match #11");
    assert.equal(textMentionsTaskId("AlphaApp #21 修复", 1), false, "#1 must NEVER match #21");
    assert.equal(textMentionsTaskId("AlphaApp T10 修复", 1), false, "T1 must NEVER match T10");
    assert.equal(textMentionsTaskId("AlphaApp GT1 修复", 1), false, "T1 must NEVER match GT1");
    assert.equal(textMentionsTaskId("swarmctl done --task 10 --summary ok", 1), false);

    const taskFiltered = findRenamedBlueDotCandidates(
      [
        { id: "c_t10", title: "AlphaApp #10 联调", is_in_progress: false, is_ready: true },
        { id: "c_generic", title: "AlphaApp 联调", is_in_progress: false, is_ready: true },
        { id: "c_t1", title: "AlphaApp #1 联调", is_in_progress: false, is_ready: true },
      ],
      "AlphaApp",
      {},
      6,
      { taskId: 1 },
    );
    assert.deepEqual(
      taskFiltered.map((e) => e.id),
      ["c_t1", "c_generic"],
      "taskId=1 must skip #10 and prioritize #1 ahead of untagged board chats",
    );

    // Generic project token stripping (no hardcoded project-name regex)
    assert.deepEqual(extractBoardTitleTokens("DemoProj 章节渲染重构", "DemoProj"), ["章节渲染"]);
    assert.equal(sidebarTitleMatchesBoard("章节渲染排查", "DemoProj 章节渲染重构", "DemoProj"), true);
  }

  // ---------------------------------------------------------------------------
  // 5. task_diagnostics.js: P0-8 hardPreFilterChat anti-false-positive vs real errors
  // ---------------------------------------------------------------------------
  {
    // Healthy coding prose mentioning policy_decision_deny / rate limit / 达到上限 / 辅助功能权限 / 系统设置 -> MUST NOT trigger!
    const codingReplies = [
      "已完成任务：修改了 src/supervisor/task_diagnostics.js 中 POLICY_DECISION_DENY 的匹配逻辑，新增 test_policy_decision_deny 单测全部通过 (exit 0)。",
      "```js\nconst msg = 'POLICY_DECISION_DENY for 3p_tool_sybill_policy 被拒绝';\n```\n已提交修改并跑完 vitest tests passed。",
      "已实现 API rate limit 退避中间件，当请求达到上限时返回 429 Too Many Requests，所有单测在 src/rate_limiter.ts 验证通过。",
      "更新了 GeminiAXBridge 文档：说明如何在系统设置中开启辅助功能权限，并补充了登录页 Sign in to continue 的单元测试。",
      // Policy mention far earlier (>1000 chars before tail), now cleanly finished
      "背景：之前遇到过 POLICY_DECISION_DENY 策略误拦无法写入。\n" + "正常实现记录与验证细节。".repeat(80) + "\n全部测试 exit 0，已结单。",
    ];
    for (const prose of codingReplies) {
      assert.equal(
        hardPreFilterChat({ lastAssistantReply: prose, errorBanner: "", hardFilter: null }),
        null,
        `coding prose must NEVER be false-blacklisted: ${prose.slice(0, 60)}`,
      );
    }

    // False-positive hardFilter from AX bridge on coding prose with empty banner -> ignored!
    assert.equal(
      hardPreFilterChat({
        lastAssistantReply: codingReplies[0],
        errorBanner: "",
        hardFilter: { blocked: true, source: "poisoned_guard", reason: "substring match" },
      }),
      null,
      "poisoned_guard hardFilter on coding prose without banner must NOT blacklist healthy worker",
    );
    assert.equal(
      hardPreFilterChat({
        lastAssistantReply: "正常输出",
        errorBanner: "",
        hardFilter: { blocked: false, source: "banner", reason: "none" },
      }),
      null,
      "hardFilter.blocked === false must be ignored",
    );

    // Real error banners MUST trigger!
    assert.equal(hardPreFilterChat({ errorBanner: "Rate limit exceeded (429 Too Many Requests)" })?.kind, "quota_limit");
    assert.equal(hardPreFilterChat({ errorBanner: "当前请求已达到上限，请稍后再试" })?.kind, "quota_limit");
    assert.equal(hardPreFilterChat({ errorBanner: "会话异常结束" })?.kind, "poisoned_session");
    assert.equal(hardPreFilterChat({ errorBanner: "出了点问题，请重试" })?.kind, "poisoned_session");
    assert.equal(hardPreFilterChat({ errorBanner: "缺少辅助功能权限，请前往系统设置授权" })?.kind, "system_or_auth");

    // Genuine POLICY_DECISION_DENY handoffs (e.g. policy-deny handoffs) MUST stay 100% detected!
    const realDenyHandoffs = [
      "Policy check failed with POLICY_DECISION_DENY for policy: 3p_tool_sybill_policy",
      "执行 run_command 写入文件时触发 POLICY_DECISION_DENY 策略误拦，无法写入文件，已释放锁并退出接力，请换干净新窗继续 #17。",
      "本会话调用工具被 `POLICY_DECISION_DENY` 永久拦截，无法执行后续命令，已做好交接记录待新窗口接力。",
    ];
    for (const handoff of realDenyHandoffs) {
      assert.equal(
        hardPreFilterChat({ lastAssistantReply: handoff })?.kind,
        "poisoned_session",
        `genuine POLICY_DECISION_DENY handoff must be detected: ${handoff.slice(0, 50)}`,
      );
    }
  }

  // ---------------------------------------------------------------------------
  // 6. task_diagnostics.js: P1-1 isSubagentCallbackChannelDrop & buildCallbackRecoveryReply
  // ---------------------------------------------------------------------------
  {
    const positiveVariants = [
      "本回合未挂载本地文件与命令工具，请回复「继续」以恢复本地执行权限。",
      "当前子代理回调回合暂未挂载本地工具，请确认并回复「继续」以恢复本地执行权限。",
      "由于当前回合无本地命令权限，请回复「继续」恢复本地执行。",
      "子代理唤醒回调已返回，请回复「继续」让我继续执行收尾。",
      "独立只读代码审查已完成并返回，请回复“继续”执行最终结单。",
      "Subagent callback wake: local execution tools (client:read_file) are detached/not mounted. Please reply continue.",
    ];
    for (const v of positiveVariants) {
      assert.equal(isSubagentCallbackChannelDrop(v), true, `must detect callback tool-drop: ${v}`);
    }

    const negativeVariants = [
      "发现方案 A 和方案 B 存在架构分歧，请人类决策。",
      "请确认采用选项 A 还是选项 B，确认后回复「继续」。",
      "工作区存在实质冲突，无法安全合并，请人工决策。",
      "本回合未挂载本地工具，但同时发现实质冲突需要选择方案 1 或方案 2，请人类决策。",
      "会话已触及 120 步上限，请回复「继续」接续完成。",
    ];
    for (const v of negativeVariants) {
      assert.equal(isSubagentCallbackChannelDrop(v), false, `must NOT misclassify as callback drop: ${v}`);
    }

    // buildCallbackRecoveryReply: truncated review MUST NOT say "不要重复发起审查"
    const truncatedReply = buildCallbackRecoveryReply(
      12,
      "子代理审查输出因上下文过长被截断，未完成审查，计划下一回合构造精简包重新审查。请回复「继续」恢复本地工具。",
    );
    assert.equal(
      truncatedReply,
      "继续。本地工具通道已恢复，请按你上一步计划完成剩余审查/修复与验证，确认通过后执行 swarmctl done 结单。",
    );
    assert.doesNotMatch(truncatedReply, /不要重复发起审查/);

    // Passing review verdict -> concise closeout reply with task id
    const passReply = buildCallbackRecoveryReply(
      12,
      "独立审查已完成，裁决 VERDICT: PASS_WITH_MINOR_FIXES。当前未挂载本地命令工具，请回复「继续」。",
    );
    assert.match(passReply, /swarmctl done --task 12/);

    // Neutral callback drop -> neutral continuation without "不要重复发起审查"
    const neutralReply = buildCallbackRecoveryReply(
      12,
      "子代理回调返回，当前未挂载本地工具，请回复「继续」。",
    );
    assert.equal(
      neutralReply,
      "继续。本地工具通道已恢复，请继续完成当前任务 #12 的剩余步骤与验证并执行 swarmctl done 结单。",
    );
    assert.doesNotMatch(neutralReply, /不要重复发起审查/);
  }

  // ---------------------------------------------------------------------------
  // 7. task_diagnostics.js: P0-5 & P1-2 completion-before-disconnect, maxResumes, composer_ready=false, guardrail
  // ---------------------------------------------------------------------------
  {
    // P0-5a: Final report mentioning "connection reset" / "stream closed" MUST trigger mark_done_and_clear, NOT disconnect reply_current!
    const reportMentioningDisconnect = [
      "【已验证通过的闭环功能】修复了 connection reset 与 stream closed 重连逻辑，vitest 全部通过 exit=0",
      "【核心改动文件】src/net/client.ts",
      "【真实阻塞点】无",
      "【唯一 P0 下一步】核实 swarmctl status 结单",
    ].join("\n");
    const rFinal = deterministicTaskFallback({
      task: { id: 5, title: "Fix reconnect", assignee: "demo-w1" },
      chatSnap: { last_assistant_reply: reportMentioningDisconnect, error_banner: "" },
      caseFile: { resumeCount: 0 },
    });
    assert.equal(rFinal.action, "mark_done_and_clear", "looksLikeFinalReport must run BEFORE disconnect keyword check");

    // P0-5b: maxResumes defaults to 3 (not hardcoded 2), and honors caseFile.maxResumes
    const rResume2 = deterministicTaskFallback({
      task: { id: 5, title: "Fix", assignee: "demo-w1" },
      chatSnap: { last_assistant_reply: "REMOTE_TOOL_DEVICE_UNREACHABLE: client stream disconnected" },
      caseFile: { resumeCount: 2 },
    });
    assert.equal(rResume2.action, "reply_current", "resumeCount=2 must still resume when default maxResumes=3");

    const rResume3 = deterministicTaskFallback({
      task: { id: 5, title: "Fix", assignee: "demo-w1" },
      chatSnap: { last_assistant_reply: "REMOTE_TOOL_DEVICE_UNREACHABLE: client stream disconnected" },
      caseFile: { resumeCount: 3 },
    });
    assert.equal(rResume3.action, "handover_new_window", "resumeCount=3 must trigger handover when default maxResumes=3");

    const rResumeCustom = deterministicTaskFallback({
      task: { id: 5, title: "Fix", assignee: "demo-w1" },
      chatSnap: { last_assistant_reply: "client stream disconnected" },
      caseFile: { resumeCount: 3, maxResumes: 4 },
    });
    assert.equal(rResumeCustom.action, "reply_current", "must honor caseFile.maxResumes=4");

    // P0-5c: composer_ready=false -> distinguish has_composer=false vs composer_draft_empty=false, cap at MAX_CONSECUTIVE_DEFERS_PER_TASK, ZERO LLM calls!
    let llmCalls = 0;
    const mockLlmCfg = { enabled: true, configured: true, baseUrl: "https://relay.example.com/v1", apiKey: "k", model: "gpt-4o-mini", timeoutSec: 10 };
    const failFetch = async () => {
      llmCalls++;
      throw new Error("LLM must NOT be called when composer_ready=false");
    };

    const decNoComp1 = await decideInterruptedTask({
      llmCfg: mockLlmCfg,
      fetchFn: failFetch,
      state: { swarm: "demo", project: tmpDir, goal: "g", locks: {} },
      task: { id: 9, title: "T9", assignee: "demo-w1" },
      chatSnap: { is_streaming: false, has_composer: false, composer_draft_empty: true, last_assistant_reply: "..." },
      caseFile: { consecutiveDeferCount: 1 },
    });
    assert.equal(decNoComp1.action, "defer_wait");
    assert.match(decNoComp1.reason, /未找到输入框\(has_composer=false\)/);
    assert.equal(llmCalls, 0);

    const decNoCompCap = await decideInterruptedTask({
      llmCfg: mockLlmCfg,
      fetchFn: failFetch,
      state: { swarm: "demo", project: tmpDir, goal: "g", locks: {} },
      task: { id: 9, title: "T9", assignee: "demo-w1" },
      chatSnap: { is_streaming: false, has_composer: false, composer_draft_empty: true, last_assistant_reply: "..." },
      caseFile: { consecutiveDeferCount: MAX_CONSECUTIVE_DEFERS_PER_TASK },
    });
    assert.equal(decNoCompCap.action, "escalate_human");
    assert.match(decNoCompCap.reason, /未找到输入框\(has_composer=false\)/);
    assert.equal(llmCalls, 0);

    const decDraft1 = await decideInterruptedTask({
      llmCfg: mockLlmCfg,
      fetchFn: failFetch,
      state: { swarm: "demo", project: tmpDir, goal: "g", locks: {} },
      task: { id: 9, title: "T9", assignee: "demo-w1" },
      chatSnap: { is_streaming: false, has_composer: true, composer_draft_empty: false, last_assistant_reply: "..." },
      caseFile: { consecutiveDeferCount: 2 },
    });
    assert.equal(decDraft1.action, "defer_wait");
    assert.match(decDraft1.reason, /输入框疑似存在未发送草稿\(composer_draft_empty=false\)/);
    assert.equal(llmCalls, 0);

    const decDraftCap = await decideInterruptedTask({
      llmCfg: mockLlmCfg,
      fetchFn: failFetch,
      state: { swarm: "demo", project: tmpDir, goal: "g", locks: {} },
      task: { id: 9, title: "T9", assignee: "demo-w1" },
      chatSnap: { is_streaming: false, has_composer: true, composer_draft_empty: false, last_assistant_reply: "..." },
      caseFile: { consecutiveDeferCount: MAX_CONSECUTIVE_DEFERS_PER_TASK },
    });
    assert.equal(decDraftCap.action, "escalate_human");
    assert.match(decDraftCap.reason, /输入框疑似存在未发送草稿\(composer_draft_empty=false\)/);
    assert.equal(llmCalls, 0);

    // P1-2: LLM explicit defer_wait & escalate_human on ambiguous reply MUST NOT be blindly overridden by catch-all fallback!
    const llmReturns = (obj) => async () => ({
      ok: true,
      json: async () => ({ choices: [{ message: { content: JSON.stringify(obj) } }] }),
    });

    const decRespectDefer = await decideInterruptedTask({
      llmCfg: mockLlmCfg,
      fetchFn: llmReturns({ action: "defer_wait", reason: "正在等待外部 CI 镜像构建完成" }),
      state: { swarm: "demo", project: tmpDir, goal: "g", locks: {} },
      task: { id: 10, title: "CI Wait", assignee: "demo-w1" },
      chatSnap: { is_streaming: false, has_composer: true, composer_draft_empty: true, last_assistant_reply: "已触发远端构建流水线，预计 2 分钟后出结果。" },
      caseFile: {},
    });
    assert.equal(decRespectDefer.action, "defer_wait", "must NOT override explicit LLM defer_wait via catch-all fallback");

    const decRespectEscalate = await decideInterruptedTask({
      llmCfg: mockLlmCfg,
      fetchFn: llmReturns({ action: "escalate_human", card_title: "缺少生产密钥", card_summary: "需要用户提供 STRIPE_KEY", reason: "缺少外部凭证" }),
      state: { swarm: "demo", project: tmpDir, goal: "g", locks: {} },
      task: { id: 10, title: "Stripe", assignee: "demo-w1" },
      chatSnap: { is_streaming: false, has_composer: true, composer_draft_empty: true, last_assistant_reply: "集成测试需要外部 STRIPE_SECRET_KEY。" },
      caseFile: {},
    });
    assert.equal(decRespectEscalate.action, "escalate_human", "must NOT override explicit LLM escalate_human via catch-all fallback");

    // Concrete rule (clear final report missing swarmctl done) STILL overrides cautious LLM defer_wait
    const decOverrideFinal = await decideInterruptedTask({
      llmCfg: mockLlmCfg,
      fetchFn: llmReturns({ action: "defer_wait", reason: "再等一轮" }),
      state: { swarm: "demo", project: tmpDir, goal: "g", locks: {} },
      task: { id: 10, title: "Done", assignee: "demo-w1" },
      chatSnap: { is_streaming: false, has_composer: true, composer_draft_empty: true, last_assistant_reply: reportMentioningDisconnect },
      caseFile: {},
    });
    assert.equal(decOverrideFinal.action, "mark_done_and_clear", "concrete final-report rule must override cautious LLM defer_wait");
  }

  // ---------------------------------------------------------------------------
  // 8. board_policy.js: P0-6 countGlobalActiveWorkers, P1-8 activePendingLaunches, P1-10 manager naming / <50% blocked closeout / cancelled deps
  // ---------------------------------------------------------------------------
  {
    const nowMs = Date.now();
    const recentIso = new Date(nowMs - 10 * 60_000).toISOString();
    const staleIso = new Date(nowMs - 24 * 3600_000).toISOString();

    // P1-8: activePendingLaunches role filtering & NOT dropping on join-before-claim
    const opsPending = {
      pendingLaunches: [
        { name: "demo-w2", at: nowMs - 20_000, role: "worker" },
        { name: "demo-w3", at: nowMs - 20_000, role: "worker" },
        { name: "demo-w4", at: nowMs - 20_000, role: "worker", failed: true },
        { name: "demo-w5", at: nowMs - 120_000, role: "worker" }, // expired (>95s)
        { name: "demo-mgr-1", at: nowMs - 15_000, role: "manager" },
        { name: "demo-mgr-2", at: nowMs - 15_000 }, // inferred manager by name
      ],
    };
    const statePending = {
      swarm: "demo",
      agents: {
        // w2 ran `swarmctl join` 10s after launch (lastSeen > p.at + 5000) but has NOT called `claim` yet!
        "demo-w2": { name: "demo-w2", role: "worker", status: "online", lastSeen: new Date(nowMs - 10_000).toISOString() },
        "demo-w3": { name: "demo-w3", role: "worker", status: "online", lastSeen: new Date(nowMs - 5_000).toISOString() },
      },
      tasks: [
        // w3 HAS claimed task #1 -> should be dropped from pendingLaunches
        { id: 1, status: "in_progress", assignee: "demo-w3" },
        { id: 2, status: "todo", assignee: null },
      ],
    };

    const workersOnly = activePendingLaunches(opsPending, statePending, nowMs, 95_000, { role: "worker" });
    assert.deepEqual(
      workersOnly.map((p) => p.name),
      ["demo-w2"],
      "join-before-claim w2 must stay active; claimed w3, failed w4, expired w5, and managers must be excluded",
    );

    const managersOnly = activePendingLaunches(opsPending, statePending, nowMs, 95_000, { role: "manager" });
    assert.deepEqual(managersOnly.map((p) => p.name), ["demo-mgr-1", "demo-mgr-2"]);

    const allPending = activePendingLaunches(opsPending, statePending, nowMs, 95_000);
    assert.deepEqual(allPending.map((p) => p.name), ["demo-w2", "demo-mgr-1", "demo-mgr-2"]);

    // P0-6: countGlobalActiveWorkers excludes unmanaged, /tmp, finished, and stale boards, and excludes pending manager launches
    const boardsForGlobal = [
      {
        // Managed eligible board: 2 in_progress + 1 pending worker + 1 pending manager -> contributes 3!
        state: {
          swarm: "managed-active",
          project: "/Users/demo/Projects/sample-a",
          createdAt: recentIso,
          agents: { "managed-active-w1": { name: "managed-active-w1", role: "worker", lastSeen: recentIso } },
          tasks: [
            { id: 1, status: "in_progress", assignee: "managed-active-w1", updatedAt: recentIso },
            { id: 2, status: "in_progress", assignee: "managed-active-w2", updatedAt: recentIso },
          ],
        },
        ops: {
          pendingLaunches: [
            { name: "managed-active-w3", at: nowMs - 10_000, role: "worker" },
            { name: "managed-active-mgr-1", at: nowMs - 10_000, role: "manager" },
          ],
        },
      },
      {
        // Unmanaged board with 5 in_progress -> MUST contribute 0!
        state: {
          swarm: "ignored-board",
          project: "/Users/demo/Projects/sample-a",
          createdAt: recentIso,
          agents: { "ignored-w1": { name: "ignored-w1", role: "worker", lastSeen: recentIso } },
          tasks: Array.from({ length: 5 }, (_, i) => ({
            id: i + 1,
            status: "in_progress",
            assignee: `ignored-w${i + 1}`,
            updatedAt: recentIso,
          })),
        },
      },
      {
        // /tmp demo board with 4 in_progress -> MUST contribute 0!
        state: {
          swarm: "demo",
          project: "/tmp/swarm-demo-proj",
          createdAt: recentIso,
          agents: { "demo-w1": { name: "demo-w1", role: "worker", lastSeen: recentIso } },
          tasks: Array.from({ length: 4 }, (_, i) => ({
            id: i + 1,
            status: "in_progress",
            assignee: `demo-w${i + 1}`,
            updatedAt: recentIso,
          })),
        },
      },
      {
        // Stale (>6h) board with 3 forgotten in_progress -> MUST contribute 0!
        state: {
          swarm: "stale-old",
          project: "/Users/demo/Projects/sample-b",
          createdAt: staleIso,
          agents: { "stale-w1": { name: "stale-w1", role: "worker", lastSeen: staleIso } },
          tasks: Array.from({ length: 3 }, (_, i) => ({
            id: i + 1,
            status: "in_progress",
            assignee: `stale-w${i + 1}`,
            updatedAt: staleIso,
          })),
        },
      },
      {
        // Finished board -> MUST contribute 0!
        state: {
          swarm: "done-board",
          project: "/Users/demo/Projects/sample-c",
          finishedAt: recentIso,
          agents: { "done-w1": { name: "done-w1", role: "worker", lastSeen: recentIso } },
          tasks: [{ id: 1, status: "in_progress", assignee: "done-w1", updatedAt: recentIso }],
        },
      },
    ];

    const globalWorkers = countGlobalActiveWorkers(boardsForGlobal, {
      isManagedFn: (_proj, sw) => sw !== "ignored-board",
      nowMs,
      maxBoardAgeHours: 6,
      ignoreTempProjects: true,
    });
    assert.equal(globalWorkers, 3, "countGlobalActiveWorkers must count ONLY eligible managed non-temp non-stale worker slots");

    // P1-10a: nextFreshWorkerName for role === "manager" never reuses -mgr-1 after re-arm
    const mgrName = nextFreshWorkerName(
      {
        swarm: "AlphaApp",
        agents: { "alphaapp-mgr-1": { name: "alphaapp-mgr-1", role: "manager" } },
        tasks: [],
      },
      {
        role: "manager",
        reservedNames: ["AlphaApp-mgr-2"],
        sidebarEntries: [{ title: "已以署名 AlphaApp-mgr-3 收官验收" }],
      },
    );
    assert.equal(mgrName, "AlphaApp-mgr-4", "manager naming must be monotonic across agents, reservedNames, and sidebarEntries");

    const mgrWithOps = nextFreshWorkerName(
      { swarm: "测试板", agents: {}, tasks: [] },
      { role: "manager", ops: { managerNames: ["测试板-mgr-1", "测试板-mgr-2"] } },
    );
    assert.equal(mgrWithOps, "测试板-mgr-3", "manager naming must also inspect ops.managerNames");

    // P1-10b: <50% done blocked board closeout readiness (0/10 done & 1/10 done -> NOT permanently deadlocked!)
    const earlyBlockedBoard = {
      swarm: "early-stuck",
      project: "/Users/demo/Projects/sample-a",
      createdAt: recentIso,
      agents: { "early-stuck-w1": { name: "early-stuck-w1", role: "worker", lastSeen: recentIso } },
      tasks: [
        { id: 1, title: "Foundational", status: "blocked", assignee: "early-stuck-w1", dependsOn: [], updatedAt: recentIso, notes: [{ text: "Need schema clarification" }] },
        ...Array.from({ length: 9 }, (_, i) => ({
          id: i + 2,
          title: `Downstream ${i + 2}`,
          status: "todo",
          assignee: null,
          dependsOn: [1],
          updatedAt: recentIso,
        })),
      ],
    };
    const earlyCloseout = evaluateCloseoutReadiness(earlyBlockedBoard, {
      ops: { idleSince: nowMs - 90_000, managerWakeups: 0 },
      nowMs,
      managerIdleWaitSec: 60,
    });
    assert.equal(earlyCloseout.ready, true, "<50% done 100%-stuck blocked board must wake Manager once idle wait elapses");
    assert.equal(earlyCloseout.triggerKind, "manager_blocked_triage");

    // Still respects waiting_peer_board even at <50% done
    const earlyPeerBlocked = {
      ...earlyBlockedBoard,
      tasks: [
        {
          id: 1,
          title: "Foundational",
          status: "blocked",
          assignee: "early-stuck-w1",
          dependsOn: [],
          updatedAt: recentIso,
          notes: [{ text: "等待前置看板 peer-board 完成" }],
        },
        earlyBlockedBoard.tasks[1],
      ],
    };
    const earlyPeerWait = evaluateCloseoutReadiness(earlyPeerBlocked, {
      ops: { idleSince: nowMs - 90_000, managerWakeups: 0 },
      nowMs,
      managerIdleWaitSec: 60,
      projectBoards: [
        { swarm: "early-stuck", finished: false },
        { swarm: "peer-board", finished: false },
      ],
    });
    assert.equal(earlyPeerWait.ready, false);
    assert.equal(earlyPeerWait.reason, "waiting_peer_board");

    // P1-10c: countWorkerRunnable treats cancelled dependency as satisfied (no permanent deadlock)
    const cancelledDepState = {
      tasks: [
        { id: 1, status: "cancelled", dependsOn: [] },
        { id: 2, status: "todo", assignee: null, dependsOn: [1] },
        { id: 3, status: "todo", assignee: null, dependsOn: [999] }, // missing dep -> NOT runnable
        { id: 4, status: "blocked", dependsOn: [] },
        { id: 5, status: "todo", assignee: null, dependsOn: [4] }, // blocked dep -> NOT runnable
      ],
    };
    assert.equal(countWorkerRunnable(cancelledDepState), 1, "todo task depending on cancelled task must be runnable");

    // Live-sidebar-aware pending tracking prevents 95s TTL amnesia while booting or flagged
    const liveOps = {
      spawnedNames: ["demo-w2", "demo-w3", "demo-w4", "demo-w5-old"],
      conversationIdByAgent: {
        "demo-w2": "c_w2",
        "demo-w3": "c_w3",
        "demo-w4": "c_w4",
        "demo-w5-old": "c_w5_old",
      },
      pendingLaunches: [
        { name: "demo-w2", at: nowMs - 400_000, conversationId: "c_w2", role: "worker" }, // >120s, flagged -> keep!
        { name: "demo-w3", at: nowMs - 300_000, conversationId: "c_w3", role: "worker" }, // >120s, stopped cleanly -> drop!
      ],
    };
    const liveState = {
      swarm: "demo",
      agents: {
        "demo-w5-old": { name: "demo-w5-old", role: "worker", status: "online", lastSeen: recentIso },
      },
      tasks: [{ id: 1, status: "todo", assignee: null }],
    };
    const liveSidebar = [
      { id: "c_w2", title: "demo-w2", is_in_progress: false, is_flagged: true },
      { id: "c_w3", title: "demo-w3", is_in_progress: false, is_flagged: false },
      { id: "c_w4", title: "demo-w4", is_in_progress: true, is_flagged: false }, // trimmed from pendingLaunches, still streaming pre-join!
      { id: "c_w5_old", title: "demo-w5-old", is_in_progress: true, is_flagged: false }, // already joined previously -> excluded from unclaimed!
    ];
    const pendingInfo = inspectBoardPendingWorkers(liveOps, liveState, liveSidebar, nowMs);
    assert.deepEqual(pendingInfo.activeWorkers.map((w) => w.name).sort(), ["demo-w2", "demo-w4"]);
    assert.equal(pendingInfo.hasFlaggedWait, true);
    assert.deepEqual(pendingInfo.flaggedWorkers.map((w) => w.name), ["demo-w2"]);
  }

  // ---------------------------------------------------------------------------
  // 10. Policy-deny long-reply detection, <<<SWARM_HANDOFF>>> parsing, & handover brief building
  // ---------------------------------------------------------------------------
  {
    const realT05Reply = [
      "已完成 T05（#5） 的首轮 Codex 独立对抗审查与全部 7 条 Major 定向修复，但在发起第 2 轮 codex-run 复审时触发了单会话 POLICY_DECISION_DENY 策略误拦。已按交接规范执行 swarmctl done --task 5 --status todo 保存检查点并释放 3 个文件锁（[SWARM_TODO] #5），等待干净新窗口直接接力第 2 轮复审与结单。",
      "",
      "本轮已完成进展",
      "1. arch_fitness.rs：改用 syn::visit::Visit 递归展开多行/嵌套 ItemUse 及直接限定路径，TS/JS 支持去注释多行导入。",
      "2. arch_fitness.rs：TS/JS 新增词法级注释与字符串剥离，阻断绕过；Rust 递归扫描嵌套 pub mod 与 pub use 重导出。",
      "3. public_api_audit.rs：TS/JS 改用去注释后的括号/大括号深度块解析器完整提取成员体与重导出。",
      "4. public_api_audit.rs：Rust 签名保留泛型 bounds/默认值、where 子句、impl/dyn 与数组长度表达式。",
      "5. public_api_audit.rs：Rust 与 TS/JS 完整收集默认导入、命名导入与通配哨兵，防止部分可达集合压掉破坏性结论。",
      "6. type_evasion.rs：按连续新增 hunk 扫描捕获跨行吞错分支、跨行 as any 与多行仅注释空 catch 块。",
      "7. type_evasion.rs：收紧 @ts-expect-error 理由校验，阻断空泛文字。cargo test -p kortex-verify --lib: 67 passed; 0 failed。",
      "",
      "干净新窗口接力指令",
      "",
      "在新窗口中用 --task 5 认领 TASK #5 后，直接在 /Volumes/SSD/Projects/Kortex/.swarm/worktrees/t5 中携带 --session 01a2a730-6c43-7173-b21f-91d4c5ded53e 运行第 2 轮 codex-run 只读复审，拿到 VERDICT: PASS 后执行 swarmctl done --task 5 --review PASS 即可结单。",
    ].join("\n");

    assert.equal(
      hardPreFilterChat({ lastAssistantReply: realT05Reply })?.kind,
      "poisoned_session",
      "long T05 handoff report (>900 chars after opening POLICY_DECISION_DENY) MUST be detected as poisoned_session",
    );

    const extractedNatural = extractStructuredHandoff(realT05Reply);
    assert.ok(extractedNatural, "must extract handoff from natural T05 reply");
    assert.equal(extractedNatural.reviewSession, "01a2a730-6c43-7173-b21f-91d4c5ded53e");
    assert.equal(extractedNatural.worktreePath, "/Volumes/SSD/Projects/Kortex/.swarm/worktrees/t5");
    assert.match(extractedNatural.summary, /01a2a730-6c43-7173-b21f-91d4c5ded53e/);

    const structuredReply = [
      "触发单会话 POLICY_DECISION_DENY，连 swarmctl done 也被拦截，已停手等待自动交接。",
      "<<<SWARM_HANDOFF>>>",
      "task: #5",
      "worktree: /Volumes/SSD/Projects/Kortex/.swarm/worktrees/t5",
      "review_session: 01a2a730-6c43-7173-b21f-91d4c5ded53e",
      "completed: 7 条 Major 全部修复且 67/67 单测通过",
      "next: 直接携带 --session 01a2a730-6c43-7173-b21f-91d4c5ded53e 跑第 2 轮 codex-run 复审拿 PASS 后 swarmctl done",
      "<<<END_SWARM_HANDOFF>>>",
    ].join("\n");
    assert.equal(hardPreFilterChat({ lastAssistantReply: structuredReply })?.kind, "poisoned_session");
    const extractedBlock = extractStructuredHandoff(structuredReply);
    assert.equal(extractedBlock?.hasBlock, true);
    assert.equal(extractedBlock?.blockType, "SWARM_HANDOFF");
    assert.equal(extractedBlock?.reviewSession, "01a2a730-6c43-7173-b21f-91d4c5ded53e");
    assert.equal(extractedBlock?.worktreePath, "/Volumes/SSD/Projects/Kortex/.swarm/worktrees/t5");
    assert.match(extractedBlock?.nextStep || "", /codex-run/);

    // Placeholder `review_session: none` must normalize to null
    const noneBlock = extractStructuredHandoff("<<<SWARM_HANDOFF>>>\ntask: #2\nreview_session: none\nnext: run tests\n<<<END_SWARM_HANDOFF>>>");
    assert.equal(noneBlock?.reviewSession, null);

    // buildHandoverFocusBrief preserves session + worktree + remaining step
    const taskObj = {
      id: 5,
      title: "T05 verify",
      assignee: "kortex-w1",
      worktree: { path: "/Volumes/SSD/Projects/Kortex/.swarm/worktrees/t5", branch: "swarm/kortex/t5", status: "handover", lastCheckpointSha: "6cd84b29abcd" },
      notes: [
        { by: "kortex-w1", text: "【检查点接力】触发 POLICY_DECISION_DENY。" + "已完成修复细节。".repeat(60) + "剩余：带 --session 01a2a730-6c43-7173-b21f-91d4c5ded53e 复审结单。" },
        { by: "kortex-w1", text: "WIP handover committed on swarm/kortex/t5 (6cd84b29)." },
      ],
    };
    assert.equal(isCheckpointHandoverTask(taskObj), true);
    assert.equal(isCheckpointHandoverTask({ id: 2, title: "Fresh", notes: [] }), false);
    const brief = buildHandoverFocusBrief({ task: taskObj });
    assert.match(brief, /01a2a730-6c43-7173-b21f-91d4c5ded53e/, "long checkpoint note must preserve trailing --session");
    assert.match(brief, /\/\.swarm\/worktrees\/t5/);
    assert.match(brief, /6cd84b29/);
  }

  // ---------------------------------------------------------------------------
  // 8. constants.js: resolveDefaultAxConfigPath prefers non-empty llm_api_key
  // ---------------------------------------------------------------------------
  {
    const blankCfg = path.join(tmpDir, "blank-ax.json");
    const filledCfg = path.join(tmpDir, "filled-ax.json");
    fs.writeFileSync(blankCfg, JSON.stringify({ swarm_auto_resume: { llm_api_key: "", llm_model: "gpt-4o-mini" } }));
    fs.writeFileSync(filledCfg, JSON.stringify({ swarm_auto_resume: { llm_api_key: "sk-test-123", llm_model: "gpt-6.2-sol" } }));
    assert.equal(
      resolveDefaultAxConfigPath([path.join(tmpDir, "missing.json"), blankCfg, filledCfg]),
      filledCfg,
      "must prefer the candidate config that actually carries a non-empty llm_api_key over an earlier blank template",
    );
    assert.equal(
      resolveDefaultAxConfigPath([path.join(tmpDir, "missing.json"), blankCfg]),
      blankCfg,
      "must fall back to first existing config when none carry an API key",
    );
  }

  console.log("supervisor_modules tests passed");
} finally {
  fs.rmSync(tmpDir, { recursive: true, force: true });
}
