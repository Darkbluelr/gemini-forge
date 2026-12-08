// OpenAI-compatible Relay LLM HTTP client & prompt builders for Swarm AI Supervisor.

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
  const isReasoningModel = /^(?:[^/]+\/)?(gpt-5|gpt-6|o1|o3|o4)(?:$|[-._\s])/i.test(model);
  let maxTokens = baseMaxTokens;
  if (effort === "low") maxTokens = Math.max(baseMaxTokens, 1000);
  else if (effort === "medium") maxTokens = Math.max(baseMaxTokens, 1800);
  else if (effort === "high" || effort === "xhigh") maxTokens = Math.max(baseMaxTokens, 2800);

  const body = {
    model,
    messages,
  };
  if (isReasoningModel) {
    body.max_completion_tokens = maxTokens;
  } else {
    body.max_tokens = maxTokens;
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

export function buildCloseoutBriefingPrompt(fallback) {
  return [
    "你是本地多 Agent 工程看板的「AI Supervisor」。当前看板已进入收官阶段，请把下面的原始事实浓缩为一份 <= 600 字的中文《阶段收官简报》，交给新打开的干净收官 Manager 窗口。",
    "要求：只陈述客观进度、待评审项、受阻根因与需验证的收口重点；严禁编造新需求或 P2/P3 扩展任务；直接输出纯中文要点，不要输出 JSON 或多余客套。",
    "",
    fallback,
  ].join("\n");
}

export function buildInterruptedTaskSystemPrompt() {
  return [
    "你是 Swarm 现场「AI Supervisor」，负责帮人类值守 Gemini App 中因断流/超步/卡顿而中断的 Worker 任务。",
    "重要判定规则：只要 chat_snapshot.composer_ready=true 且 is_streaming=false，就说明该会话已完全空闲且输入框可立即接收回复！unread_dot=false 仅代表侧边栏未读蓝点已被查看，绝不代表会话不可接收回复，禁止据此返回 defer_wait！",
    "你只能输出一个严格 JSON 对象，不要附加任何解释或 Markdown。action 必须是以下 5 选 1：",
    '1) {"action":"reply_current","reply":"简短中文续跑指令(<=120字，严禁任何破坏性shell命令)","reason":"原因"} — 适合明确断流/步数上限/工具超时/Worker明确要求回复继续且原窗口健康。',
    '2) {"action":"handover_new_window","handoff_brief":"给新窗口的<=260字中文交接摘要","reason":"原因"} — 适合原窗口已连续多次断流、上下文污染或卡死，需要干净新窗接力。',
    '3) {"action":"defer_wait","reason":"原因"} — 仅适合输入框未就绪/仍有草稿/明显还在等待外部前置依赖时暂缓一轮。',
    '4) {"action":"mark_done_and_clear","reason":"原因"} — 适合确认该窗口已答完/提交完成/空闲。',
    '5) {"action":"escalate_human","card_title":"<=40字标题","card_summary":"<=180字事实摘要","recommendation":"1句建议","reason":"原因"} — 仅适合 Worker 明确请求人工决策（方案 A/B、实质冲突、外部凭证缺失）时。',
    "补充判定：看板上该任务仍为 in_progress；若 last_assistant_reply 是收尾汇报（如【已验证通过的闭环功能】/【唯一 P0 下一步】或建议运行 swarmctl status 核实结单），说明 Worker 漏提交 swarmctl done，必须返回 mark_done_and_clear；会话空闲但信息不足时也返回 mark_done_and_clear（Supervisor 会发送「完成则结单、未完成则继续」的安全催单），禁止仅因把握不足就 escalate_human。",
  ].join("\n");
}
