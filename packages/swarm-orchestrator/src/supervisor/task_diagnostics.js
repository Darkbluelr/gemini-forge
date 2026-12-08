// Task-level pre-filters, callback-drop/step-cap classifiers, deterministic fallback rules, and LLM decision guardrails.

import {
  DANGEROUS_REPLY_TOKENS,
  MAX_CALLBACK_RECOVERIES_PER_TASK,
  MAX_CONSECUTIVE_DEFERS_PER_TASK,
  MAX_REPLY_LEN,
} from "./constants.js";
import {
  buildInterruptedTaskSystemPrompt,
  callRelayLlm,
  extractJsonObjectFromLlm,
} from "./llm_client.js";
import { collectProjectLocks, readGitBrief } from "./board_policy.js";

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

function stripFencedCodeBlocks(text) {
  return String(text || "").replace(/```[\s\S]*?```/g, " ");
}

function looksLikeCodingWorkProse(text) {
  const raw = String(text || "");
  if (!raw.trim()) return false;
  if (/```/.test(raw)) return true;
  if (/【(?:已验证通过的闭环功能|核心改动文件|真实阻塞点|唯一\s*p0\s*下一步)】/i.test(raw)) return true;
  if (/(?:^|[\s(`"'/])(?:src|tests?|scripts|desktop-shell|workers)\/[\w./-]+\.(?:[jt]sx?|py|rs|md|json)/i.test(raw)) return true;
  if (/\b(?:vitest|pytest|jest|eslint|tsc\s+--noemit|swarmctl|gbatch|exit\s*[=:]?\s*0|tests?\s+passed)\b/i.test(raw)) return true;
  if (/(?:已(?:完成|修复|实现|更新|补充|提交|重构)|(?:修改|更新|新增|补充|重构)了|单元测试|回归测试|单测|中间件|代码审查|测试通过)/.test(raw)) return true;
  return false;
}

function matchBannerHardStop(errorBanner) {
  const banner = String(errorBanner || "").trim();
  if (!banner) return null;
  const low = banner.toLowerCase();

  if (
    low.includes("3p_tool_sybill_policy") ||
    low.includes("policy_decision_deny") ||
    (low.includes("sybill") && low.includes("deny")) ||
    low.includes("会话异常结束") ||
    low.includes("出了点问题")
  ) {
    return {
      kind: "poisoned_session",
      reason: `会话错误横幅触发拦截 (${banner.slice(0, 80)})，需标记旧会话并换干净新窗`,
    };
  }

  if (
    low.includes("usage limit") ||
    low.includes("quota exceeded") ||
    low.includes("rate limit") ||
    low.includes("too many requests") ||
    /\b429\b/.test(low) ||
    low.includes("用量限额") ||
    low.includes("额度已用尽") ||
    low.includes("达到上限") ||
    low.includes("请求过于频繁")
  ) {
    return {
      kind: "quota_limit",
      reason: "命中账号额度或限流上限，停止自动重试并等待人工处理",
    };
  }

  if (
    low.includes("辅助功能权限") ||
    low.includes("accessibility permission") ||
    low.includes("请先登录") ||
    low.includes("sign in to continue") ||
    low.includes("two-factor") ||
    low.includes("验证码") ||
    low.includes("需要密码")
  ) {
    return {
      kind: "system_or_auth",
      reason: "需要系统权限、账号登录或人工认证，停止自动操作",
    };
  }

  return null;
}

function hasGenuinePolicyDenyInReply(lastAssistantReply) {
  const raw = String(lastAssistantReply || "");
  if (!raw.trim()) return false;
  const prose = stripFencedCodeBlocks(raw);
  // Inspect only the tail (~700 chars) so earlier discussion of a policy bug never poisons a completed turn
  const tail = prose.slice(-700);
  if (!tail.trim()) return false;

  // Enforce identifier boundaries so test names like `test_policy_decision_deny` never trigger
  const hasPolicyToken =
    /(?<![a-z0-9_])(?:3p_tool_sybill_policy|policy_decision_deny)(?![a-z0-9_])/i.test(tail) ||
    (/\bsybill\b/i.test(tail) && /\bdeny\b/i.test(tail)) ||
    (/永久拦截/.test(tail) && /(?:run_command|client:)/i.test(tail));
  if (!hasPolicyToken) return false;

  const hasOperationalRefusal =
    /(?:policy check failed|for policy:\s*3p_tool_sybill_policy|策略(?:误判|误拦|拦截)|被(?:策略)?(?:拒绝|拦截)|无法(?:写|写入|执行|调用|运行|继续)|永久拦截|退出接力|交接|已释放锁|释放锁|停靠[^\n。]{0,12}检查点|触发[^\n。]{0,20}(?:限制|拦截|策略|policy_decision_deny)|tool[^\n。]{0,24}(?:denied|blocked|refused))/i.test(tail);
  if (!hasOperationalRefusal) return false;

  const isPassingTestOrFixSummary =
    /(?:tests?\s+passed|vitest|pytest|assert\.|回归测试|用例通过|单测通过|修复了[^\n。]{0,30}(?:误判|拦截|过滤))/i.test(tail) &&
    !/(?:policy check failed|无法(?:写|写入|执行|调用|继续)|被(?:策略)?(?:拒绝|拦截)|退出接力|已释放锁|释放锁|永久拦截)/i.test(tail);

  return !isPassingTestOrFixSummary;
}

export function hardPreFilterChat({ lastAssistantReply = "", errorBanner = "", hardFilter = null } = {}) {
  const bannerRaw = String(errorBanner || "").trim();
  const replyRaw = String(lastAssistantReply || "");

  if (hardFilter && typeof hardFilter === "object" && hardFilter.blocked !== false) {
    const src = String(hardFilter.source || "").toLowerCase();
    const reason = String(hardFilter.reason || "AX 桥接硬拦截");
    const fromBanner = src.includes("banner") || src.includes("dialog") || Boolean(bannerRaw);
    const codingProse = looksLikeCodingWorkProse(replyRaw);

    if (src === "poisoned_guard") {
      if (fromBanner || !replyRaw.trim() || hasGenuinePolicyDenyInReply(replyRaw)) {
        return { kind: "poisoned_session", reason };
      }
      // Ignore false-positive poisoned_guard when triggered only by coding/test prose
    } else if (fromBanner || !codingProse || !replyRaw.trim()) {
      return { kind: "hard_stop", reason };
    }
  }

  // Error banners from the Gemini App UI are high-signal operational errors
  const bannerHit = matchBannerHardStop(bannerRaw);
  if (bannerHit) return bannerHit;

  if (!replyRaw.trim()) return null;

  // Genuine POLICY_DECISION_DENY / 3p_tool_sybill_policy refusal in the reply tail
  if (hasGenuinePolicyDenyInReply(replyRaw)) {
    return {
      kind: "poisoned_session",
      reason: "会话触发工具安全策略误判拦截 (3p_tool_sybill_policy / POLICY_DECISION_DENY，单会话上下文受污染，非账号风控)，需标记旧会话并换干净新窗",
    };
  }

  // For quota / system-auth detection from raw assistant reply (without an errorBanner),
  // strictly avoid false-positives on normal engineering/coding/test prose.
  if (!looksLikeCodingWorkProse(replyRaw)) {
    const prose = stripFencedCodeBlocks(replyRaw).trim();
    if (prose.length <= 360) {
      if (
        /(?:you(?:'ve| have)\s+reached\s+(?:your\s+)?(?:current\s+)?(?:usage|rate|quota)\s+limit|quota\s+exceeded|too\s+many\s+requests[^\n]{0,40}(?:try again|later)|rate\s+limit\s+exceeded|用量限额|额度已用尽|(?:当前|您的|账号|请求|调用)(?:额度|用量|频率|配额)已?达到上限)/i.test(prose)
      ) {
        return {
          kind: "quota_limit",
          reason: "命中账号额度或限流上限，停止自动重试并等待人工处理",
        };
      }

      if (
        /^\s*(?:请在系统设置中(?:授予|开启|允许)[^\n]{0,20}辅助功能权限|please\s+(?:grant|enable)\s+accessibility\s+permission|请先登录|please\s+sign\s+in\s+to\s+continue|sign\s+in\s+to\s+continue|enter\s+(?:your\s+)?(?:two-factor|2fa|verification)\s+code|请输入(?:验证码|密码)|需要(?:输入)?密码(?:以继续|才能))/im.test(prose)
      ) {
        return {
          kind: "system_or_auth",
          reason: "需要系统权限、账号登录或人工认证，停止自动操作",
        };
      }
    }
  }

  return null;
}

export function isSubagentCallbackChannelDrop(text) {
  const raw = String(text || "");
  const lower = raw.toLowerCase();
  if (!lower.trim()) return false;

  // Fail-closed: never hijack a genuine human business/design choice or merge conflict.
  // Note: polite "请确认" paired with a tool-drop recovery prompt (e.g. "请确认并回复「继续」以恢复本地执行权限")
  // is allowed as long as no business/design decision or conflict cue is present.
  const asksHardHumanDecision =
    /人工决策|人类决策|请人类(?:决策|拍板|确认)|实质冲突|无法安全合并|方案\s*[ab12](?!\d)|选项\s*[ab12](?!\d)/i.test(raw);
  if (asksHardHumanDecision) return false;

  const hasDirectChineseToolDrop =
    /未随回调挂载|回调(?:回合)?暂?未挂载本[机地]|暂?未挂载[^\n。]{0,20}(?:本[机地]|命令|文件|终端|工具|执行|权限|通道)|本[机地](?:命令|工具|文件|终端|执行){1,2}(?:通道|权限)?[^\n。]{0,24}(?:暂?未挂载|未挂载|暂不可用|不可用|丢失|断开)|无本[机地][^\n。]{0,16}(?:工具|命令|文件|终端|执行|权限|通道)|恢复本[机地][^\n。]{0,16}(?:执行|工具|命令|文件|终端|权限|通道)|(?:本[机地]文件与命令工具|本[机地]执行权限)[^\n。]{0,24}(?:暂?未挂载|未挂载|暂不可用|不可用|恢复|继续|断开|丢失)|(?:缺少|没有|暂?未挂载|恢复)[^\n。]{0,12}(?:本[机地]文件与命令工具|本[机地]执行权限)/.test(raw) ||
    /client:(?:run_command|read_file|write_file|edit_file)[^\n]{0,40}(?:未随回调|未挂载|不可用|not attached|not mounted|detached|unavail|missing)/i.test(lower);
  if (hasDirectChineseToolDrop) {
    return true;
  }

  const hasCallbackCue =
    /automated subagent execution update|云端子代理回调|子代理(?:自动|唤醒)?回调|subagent[^\n]{0,28}(?:callback|wake(?:up)?|update)|(?:callback|wake(?:up)?)[^\n]{0,28}subagent/i.test(lower);
  const hasContinueOrRecoverCue =
    /继续|恢复|\bcontinue\b|\bresume\b/i.test(raw);
  const hasLocalToolDropCue =
    /client:(?:run_command|read_file|write_file|edit_file)|本[机地](?:命令|工具|文件|终端|执行){1,2}(?:通道|权限)?|(?:run_command|read_file)[^\n]{0,30}(?:未挂载|不可用|not attached|not mounted|detached|unavail|missing)|(?:local\s+(?:execution|shell|tools?|file|command)|client:read_file)[^\n]{0,40}(?:unavail|missing|not attached|not mounted|detached|drop)|(?:detached|not mounted|not attached)[^\n]{0,30}local/i.test(lower);

  if (hasCallbackCue && (hasLocalToolDropCue || hasContinueOrRecoverCue)) {
    return true;
  }

  // Independent review subagent returned + worker asks user to reply "继续"
  const hasReviewCallbackDone =
    /(?:独立[^\n。]{0,24}审查|审查子代理)[^\n。]{0,24}(?:完成|通过|返回)/.test(raw) &&
    /回复\s*[「"“『'【]?\s*继续/.test(raw);
  if (hasReviewCallbackDone) {
    return true;
  }

  // English subagent/callback/wake + local tool detached/not mounted + continue
  const hasEnglishCallback = /(?:subagent|callback|wake)/i.test(lower);
  const hasEnglishLocalDrop = /(?:local\s+(?:execution|shell|tools?|file)|client:read_file|client:run_command|detached|not mounted|not attached)/i.test(lower);
  if (hasEnglishCallback && hasEnglishLocalDrop && /\bcontinue\b/i.test(lower)) {
    return true;
  }

  return false;
}

export function buildCallbackRecoveryReply(taskId, lastReplyText = "") {
  const raw = String(lastReplyText || "");
  const idTag = taskId != null ? String(taskId) : "";

  // Case 1: Review was truncated / over-length / incomplete and needs retry or streamlined review packet
  if (/(?:截断|过长|重新审查|精简包|补审|未完成审查|审查未完成|上下文超限|输出被截断|truncat)/i.test(raw)) {
    return "继续。本地工具通道已恢复，请按你上一步计划完成剩余审查/修复与验证，确认通过后执行 swarmctl done 结单。";
  }

  // Case 2: Explicit completed passing review verdict -> close cleanly without re-running reviewer
  if (/(?:VERDICT\s*[:：]\s*(?:PASS_WITH_MINOR_FIXES|PASS)\b|审查(?:已)?通过|复审(?:已)?通过|独立(?:代码)?审查通过)/i.test(raw)) {
    const taskFlag = idTag ? ` --task ${idTag}` : "";
    return `继续：本地命令通道已恢复。请直接基于已收到的通过裁决完成收尾（若有 Minor 修复请就地修完并重跑最小验证），随后带 --review 与 --review-ref 执行 swarmctl done${taskFlag} 结单，不要重复调用审查子代理。`;
  }

  // Case 3: Neutral continuation
  return `继续。本地工具通道已恢复，请继续完成当前任务 #${idTag || "?"} 的剩余步骤与验证并执行 swarmctl done 结单。`;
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

export function deterministicTaskFallback({ task, chatSnap, caseFile }) {
  const reply = String(chatSnap?.last_assistant_reply || "");
  const banner = String(chatSnap?.error_banner || "");
  const combined = `${reply}\n${banner}`.toLowerCase();

  // P0-5: Distinguish missing composer vs non-empty draft when composer_ready=false, and break out of infinite defer loops
  const hasComposer = chatSnap?.has_composer !== false;
  const draftEmpty = chatSnap?.composer_draft_empty !== false;
  if (!chatSnap?.is_streaming && (!hasComposer || !draftEmpty)) {
    const consecutiveDeferCount = Number(caseFile?.consecutiveDeferCount || 0);
    const diagReason = !hasComposer
      ? "未找到输入框(has_composer=false)"
      : "输入框疑似存在未发送草稿(composer_draft_empty=false)";
    if (consecutiveDeferCount >= MAX_CONSECUTIVE_DEFERS_PER_TASK) {
      return {
        action: "escalate_human",
        card_title: `${task?.assignee || "Worker"} · #${task?.id ?? "?"} 输入框连续未就绪`,
        card_summary: `连续 ${consecutiveDeferCount} 轮检测到${diagReason}，已达到暂缓上限，请检查 Gemini 窗口状态或换新窗接管。`,
        recommendation: !hasComposer
          ? "请检查该会话窗口是否异常折叠/卡死，或点击换新窗接管。"
          : "请检查输入框中的未发送草稿是否需要手动发送或清空。",
        reason: `连续 ${consecutiveDeferCount} 轮${diagReason}，超过 ${MAX_CONSECUTIVE_DEFERS_PER_TASK} 次暂缓上限转人工处理`,
        source: "rules_composer_not_ready",
        skipLlm: true,
        concreteRule: true,
      };
    }
    return {
      action: "defer_wait",
      reason: `${diagReason}，暂缓一轮观察 (${consecutiveDeferCount + 1}/${MAX_CONSECUTIVE_DEFERS_PER_TASK})`,
      source: "rules_composer_not_ready",
      skipLlm: true,
      concreteRule: true,
    };
  }

  const explicitContinueOrStepCap =
    /(?:请\s*回复|回复)\s*[「"“『'【]?\s*继续|步数上限|步数触顶|触及\s*120\s*步|120\s*步上限/i.test(combined);
  const asksHumanDecision =
    combined.includes("人工决策") ||
    combined.includes("人类决策") ||
    combined.includes("请确认") ||
    combined.includes("方案 a") ||
    combined.includes("方案 b") ||
    combined.includes("选项 a") ||
    combined.includes("选项 b") ||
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
        concreteRule: true,
      };
    }
    return {
      action: "reply_current",
      reply: buildCallbackRecoveryReply(task.id, reply),
      reason: "检测到云端子代理回调未挂载本地命令通道，确定性秒回恢复通道（不计入异常续跑上限）",
      source: "rules_subagent_callback",
      skipLlm: true,
      preserveResumeBudget: true,
      concreteRule: true,
    };
  }

  // Explicit human decision / conflict takes priority over disconnect/completion auto-actions
  if (asksHumanDecision) {
    return {
      action: "escalate_human",
      card_title: `${task.assignee || "Worker"} · #${task.id} 等待决策`,
      card_summary: reply.slice(-260) || "Worker 提出冲突或方案分歧，等待人工确认。",
      reason: "检测到冲突或人工决策请求",
      source: "rules",
      concreteRule: true,
    };
  }

  // P0-5: Check completion / final report BEFORE disconnect check so a final report discussing
  // fixed network/connection-reset bugs is NEVER misclassified as a stream disconnect!
  if (
    combined.includes("[swarm_idle]") ||
    combined.includes("已提交结单") ||
    combined.includes("已完成任务") ||
    (combined.includes("swarmctl done") && combined.includes("exit 0"))
  ) {
    return {
      action: "mark_done_and_clear",
      reason: "对话已回复完成或空闲",
      source: "rules",
      concreteRule: true,
    };
  }

  // Worker wrote a final report (AGENTS.md four-section format / verified exit codes / "next: swarmctl status/done")
  // without asking to continue -> it forgot `swarmctl done`. Nudge it to submit (or mark blocked).
  if (!explicitContinueOrStepCap && !banner.trim() && looksLikeFinalReport(reply)) {
    return {
      action: "mark_done_and_clear",
      reason: "会话已输出收尾汇报但看板仍为 in_progress（漏提交 swarmctl done）",
      source: "rules",
      concreteRule: true,
    };
  }

  if (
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
  ) {
    const maxResumes = Math.max(1, Number(caseFile?.maxResumes) || 3);
    if ((caseFile?.resumeCount || 0) >= maxResumes) {
      return {
        action: "handover_new_window",
        handoff_brief: `任务 #${task.id}（${task.title}）原窗口多次断流，请用 swarmctl claim 或直接接手检查当前改动并完成验证与 swarmctl done。`,
        reason: `连续断流已达 ${maxResumes} 次，直接换干净新窗口接力`,
        source: "rules",
        concreteRule: true,
      };
    }
    return {
      action: "reply_current",
      reply: `继续完成 #${task.id} 剩余步骤并运行验证，通过后提交 swarmctl done。`,
      reason: "检测到工具断流/步数上限/网络错误，原窗口发送续跑指令",
      source: "rules",
      concreteRule: true,
    };
  }

  // Idle composer, no disconnect / decision / final-report signal: the worker's turn simply ended while open.
  // Mark as catch-all fallback (concreteRule: false) so an explicit LLM defer_wait / escalate_human is respected.
  return {
    action: "mark_done_and_clear",
    reason: "会话空闲且无断流/决策信号，任务仍为 in_progress：催其补交 swarmctl done 或继续完成",
    source: "rules",
    concreteRule: false,
    isCatchAllFallback: true,
  };
}

export function parseSupervisorPrescription(rawText) {
  const obj = extractJsonObjectFromLlm(rawText);
  if (!obj || typeof obj !== "object") return null;
  const allowed = new Set(["reply_current", "handover_new_window", "defer_wait", "mark_done_and_clear", "escalate_human"]);
  const action = String(obj.action || "").trim();
  if (!allowed.has(action)) return null;

  const reason = String(obj.reason || "AI Supervisor 裁决").trim().slice(0, 180);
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
      card_title: String(obj.card_title || "需要人工批示").trim().slice(0, 100),
      card_summary: String(obj.card_summary || reason).trim().slice(0, 300),
      recommendation: String(obj.recommendation || "").trim().slice(0, 160),
      reason,
      source: "llm",
    };
  }
  return { action, reason, source: "llm" };
}

export async function decideInterruptedTask({
  llmCfg,
  fetchFn = fetch,
  state,
  task,
  chatSnap,
  caseFile,
  loadedBoards = [],
  maxResumes = null,
}) {
  const effectiveCase =
    maxResumes != null && caseFile?.maxResumes == null
      ? { ...(caseFile || {}), maxResumes }
      : caseFile;
  const fallback = deterministicTaskFallback({ task, chatSnap, caseFile: effectiveCase });
  const hasComposer = chatSnap?.has_composer !== false;
  const draftEmpty = chatSnap?.composer_draft_empty !== false;
  const composerReady = Boolean(!chatSnap?.is_streaming && hasComposer && draftEmpty);

  // P0-5: Never burn an external LLM call when composer_ready=false (either streaming, missing composer, or pending draft).
  if (!composerReady) {
    if (chatSnap?.is_streaming) {
      return {
        action: "defer_wait",
        reason: "会话正在流式输出中，暂缓一轮",
        source: "rules",
        skipLlm: true,
      };
    }
    return fallback;
  }

  // Deterministic fast-path (e.g. cloud subagent callback dropped local tool channel):
  // skip the external LLM round-trip when the composer is already idle & ready.
  if (fallback?.skipLlm && composerReady) return fallback;
  if (!llmCfg?.enabled || !llmCfg?.configured) return fallback;

  const lockInfo = collectProjectLocks(
    loadedBoards.length ? loadedBoards : [{ state }],
    state.project || null,
    state.swarm || "default",
    task.assignee || "",
  );
  const gitShort = readGitBrief(state.project, "status");

  const sanitizedChronicle = (effectiveCase?.chronicle || []).slice(-5).map((item) => ({
    ...item,
    note: String(item?.note || "").replace(/\bis_ready=/g, "unread_dot="),
  }));

  const briefPayload = {
    board: state.swarm,
    goal: String(state.goal || "").slice(0, 180),
    task: { id: task.id, title: task.title, assignee: task.assignee, progress: task.progress || 0 },
    case_history: {
      resume_count: effectiveCase?.resumeCount || 0,
      callback_recovery_count: effectiveCase?.callbackRecoveryCount || 0,
      handover_count: effectiveCase?.handoverCount || 0,
      nudge_count: effectiveCase?.nudgeCount || 0,
      consecutive_defer_count: effectiveCase?.consecutiveDeferCount || 0,
      chronicle: sanitizedChronicle,
    },
    other_agent_locks: lockInfo.sameBoard,
    cross_board_project_locks: lockInfo.crossBoard,
    cross_board_lock_conflicts: lockInfo.conflicts.slice(0, 5),
    git_status_head: gitShort,
    chat_snapshot: {
      is_streaming: Boolean(chatSnap?.is_streaming),
      has_composer: hasComposer,
      composer_draft_empty: draftEmpty,
      composer_ready: composerReady,
      error_banner: chatSnap.error_banner || "",
      last_assistant_reply: String(chatSnap.last_assistant_reply || "").slice(-1100),
    },
  };

  const sys = buildInterruptedTaskSystemPrompt();

  const raw = await callRelayLlm(
    llmCfg,
    [
      { role: "system", content: sys },
      { role: "user", content: JSON.stringify(briefPayload) },
    ],
    { baseMaxTokens: 420, fetchFn },
  );
  const parsed = parseSupervisorPrescription(raw);

  // P1-2 Guardrail: Only override overly cautious LLM defer_wait / escalate_human when a CONCRETE
  // deterministic rule fired (e.g. explicit step-cap continue, disconnect, or clear final report missing swarmctl done).
  // NEVER blindly override an explicit LLM defer_wait or escalate_human with the catch-all idle fallback!
  const shouldOverrideLlm =
    composerReady &&
    lockInfo.conflicts.length === 0 &&
    Boolean(fallback?.concreteRule) &&
    (
      (parsed?.action === "defer_wait" && (fallback.action === "reply_current" || fallback.action === "mark_done_and_clear")) ||
      (parsed?.action === "escalate_human" && fallback.action === "mark_done_and_clear")
    );
  if (shouldOverrideLlm) {
    return {
      ...fallback,
      reason: `${fallback.reason}（已覆盖保守 ${parsed.action}）`,
    };
  }
  return parsed || fallback;
}
