// Scenario A one-shot macOS desktop launcher bridge for Swarm Board.
// Hard guardrails:
//   - Max 15 workers per host CLI call (HARD_MAX_WORKERS = 15), paced in waves of 2.
//   - Strictly one-shot: no loops, no auto-"continue", no approval/permission dialog clicking.
//   - Always returns copy-ready fallback prompts and actionable diagnostics on permission/sandbox errors.

import { execFile, spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

export const HARD_MAX_WORKERS = 15;
function resolveDefaultLauncherBin() {
  const candidates = [
    "/opt/homebrew/lib/gemini-mcp/bin/swarm-window-launcher",
    "/usr/local/lib/gemini-mcp/bin/swarm-window-launcher",
  ];
  for (const c of candidates) {
    if (fs.existsSync(c)) return c;
  }
  return candidates[0];
}

export const DEFAULT_LAUNCHER_BIN = resolveDefaultLauncherBin();
export const DEFAULT_AX_BRIDGE_URL = "http://127.0.0.1:56433";

async function tryLaunchViaAxBridge(payload, timeoutMs = 55_000) {
  const home = process.env.SWARM_MCP_HOME || path.join(os.homedir(), ".swarm-mcp");
  const tokenPath = path.join(home, "ax-bridge.token");
  let token = "";
  try {
    token = fs.readFileSync(tokenPath, "utf8").trim();
  } catch {
    return null;
  }
  if (!token) return null;
  const bridgeUrl = String(process.env.SWARM_AX_BRIDGE_URL || DEFAULT_AX_BRIDGE_URL).replace(/\/+$/, "");
  try {
    const res = await fetch(`${bridgeUrl}/launch-workers`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        authorization: `Bearer ${token}`,
      },
      body: JSON.stringify(payload),
      signal: AbortSignal.timeout(timeoutMs),
    });
    const json = await res.json().catch(() => null);
    if (json && typeof json === "object" && ("ok" in json || "results" in json)) {
      return json;
    }
    return null;
  } catch {
    return null;
  }
}

export function normalizeWorkerName(raw) {
  return String(raw || "")
    .trim()
    .toLowerCase()
    .replace(/\s+/g, "-");
}

export function buildManagerPrompt({ project, swarm = "", goal = "" } = {}) {
  const cleanSwarm = String(swarm || "").trim();
  const useNamed = cleanSwarm && cleanSwarm !== "default";
  const swarmValue = useNamed ? cleanSwarm : "<本次任务中文名>";
  const projFlag = project ? ` --project "${project}"` : "";
  const swarmFlag = ` --swarm "${swarmValue}"`;
  return [
    `You are the MANAGER on a local Swarm Board${useNamed ? ` "${cleanSwarm}"` : ""}${project ? ` in "${project}"` : ""}.`,
    `SWARM NAMING RULE (STRICT): NEVER use "--swarm default". ${useNamed ? `Keep using the board name "${cleanSwarm}" on every swarmctl command.` : `Derive a concise task name (4–12 chars, e.g. "用户认证重构" / "支付模块迁移" / "搜索性能优化") from the user's goal and replace "${swarmValue}" with that exact name across ALL swarmctl commands.`}`,
    `ZERO-MCP + STOP-ON-IDLE PROTOCOL (use run_command with /opt/homebrew/bin/swarmctl & /opt/homebrew/bin/gbatch; NEVER call list_mcp, view_file on code, grep_search, list_dir, find_by_name, or poll in a loop; inspect screenshots with \`gbatch image <paths...>\`):`,
    `1. Inspect codebase with gbatch (read/refs/tree/sym/outline/image) and join the board: \`/opt/homebrew/bin/swarmctl join${projFlag}${swarmFlag} --agent manager --role manager --goal "${goal || "<填写本次任务目标>"}"\`.`,
    `2. Save shared architecture contracts via \`swarmctl note-set${projFlag}${swarmFlag} --agent manager --key contract --value "..."\`.`,
    `3. Batch-create disjoint file-ownership tasks (with \`depends_on\` for waves) in ONE call via \`swarmctl create${projFlag}${swarmFlag} --agent manager <<'JSON' ... JSON\`.`,
    `4. IMMEDIATELY STOP THIS TURN after creating tasks (0 quota burn). Tell the user the exact Chinese board name and how many Wave 1 tasks are ready so they can select that board and click "启动本波" on http://127.0.0.1:56432. NEVER loop or wait on inbox.`,
  ].join("\n");
}

export function buildManagerCloseoutPrompt({ name = "manager-closeout", project, swarm = "default", briefing = "", reason = "全部前置波次已完成，进入终验核查与结项" } = {}) {
  const cleanName = normalizeWorkerName(name) || "manager-closeout";
  const cleanSwarm = String(swarm || "default").trim() || "default";
  const baseFlags = `${project ? ` --project "${project}"` : ""} --swarm "${cleanSwarm}" --agent "${cleanName}"`;
  const cleanBrief = String(briefing || "").trim().slice(0, 1500);
  const lines = [
    cleanName,
    `请帮我作为${project ? `项目 ${project} ` : ""}本地任务看板「${cleanSwarm}」的终验协调负责人，完成最后阶段的核查、阻塞处置与结项收尾（本次协同署名使用 ${cleanName}）。`,
    `触发原因：${String(reason || "终验核查").trim()}`,
  ];
  if (cleanBrief) {
    lines.push(`阶段简报（由 Swarm Supervisor 汇总）：\n${cleanBrief}`);
  }
  lines.push(
    `请按以下步骤处理：`,
    `1. 先运行 \`/opt/homebrew/bin/swarmctl join${baseFlags} --role manager && /opt/homebrew/bin/swarmctl status${baseFlags}\` 核对看板实时进度、剩余任务（review / blocked / todo）与共享说明。`,
    `2. 严格聚焦既有目标收尾（全程禁止调用内置 \`view_file\`（代码/文本）、\`grep_search\` / \`list_dir\` / \`find_by_name\`，读取/检索/符号定位/校验统一走 \`run_command\` + \`/opt/homebrew/bin/gbatch\`；单文件复杂引号/正则改码可用原生 \`multi_replace_file_content\` / \`replace_file_content\`，跨文件原子改动用 \`gbatch patch\`；查看截图用 \`/opt/homebrew/bin/gbatch image <路径...>\` 本地离线 OCR 与视觉诊断）：`,
    `   - 若有 review 任务，用 \`/opt/homebrew/bin/gbatch\`（read / refs / sym / outline / check / image）检查改动与校验结果，通过则执行 \`swarmctl done${baseFlags} --task <id> --status done --summary "..."\`，不通过则退回 \`--status todo\` 并写清修改点。`,
    `   - 若有 blocked 任务或遗留收尾项，确认真实根因并就地收口、拆出最小修复项，或明确汇报需我拍板的阻塞点。`,
    `   - 若全部任务均已 done 且末项任务结果已包含完整 Gate 验证通过证据，直接做定向核查/抽验即可，无需盲目重跑耗时全仓大套件；发现缺口再补最小范围校验。`,
    `   - 严禁在既有目标之外临时发散新需求或 P2/P3 扩展项。`,
    `   - 提速纪律：同一轮只发 1 个 run_command（App 会把并发命令串行排队），把读/搜/改/测合并成一次 \`/opt/homebrew/bin/gbatch batch\`（JSON steps：read/refs/run 并行、patch 原子、check 收尾）；构建/测试转后台时调用 command_status 并设 WaitDurationSeconds=45，禁止短间隔轮询，禁止调用 list_mcp。`,
    `3. 所有有效任务验收通过且无未解阻塞后，通过 \`/opt/homebrew/bin/swarmctl finish${baseFlags} --summary "<终验结论与验证退出码>"\` 正式结项，然后直接总结回复结束本轮。`,
  );
  return lines.join("\n");
}

export function extractTaskBadge(taskId, taskTitle = "") {
  const titleStr = String(taskTitle || "");
  const m = titleStr.match(/\[(T\d+)\]|\b(T\d{2,})\b/i);
  if (m) return (m[1] || m[2]).toUpperCase();
  const tid = Number.isInteger(Number(taskId)) && Number(taskId) > 0 ? Number(taskId) : null;
  return tid != null ? `T${String(tid).padStart(2, "0")}` : null;
}

export function buildWorkerLaunchPrompt({
  name,
  role = "worker",
  project,
  swarm = "default",
  focus,
  mode = "mcp",
  requireReview = false,
  isolationMode = "worktree",
  taskId = null,
  taskTitle = null,
}) {
  const cleanName = normalizeWorkerName(name);
  const cleanRole = String(role || "worker").trim().toLowerCase() || "worker";
  const cleanSwarm = String(swarm || "default").trim() || "default";
  const cleanIsolation = String(isolationMode || "worktree").trim().toLowerCase() === "shared" ? "shared" : "worktree";

  if (mode === "cli") {
    const baseFlags = `${project ? ` --project "${project}"` : ""} --swarm "${cleanSwarm}" --agent "${cleanName}"`;
    const targetTaskId = Number.isInteger(Number(taskId)) && Number(taskId) > 0 ? Number(taskId) : null;
    const badge = extractTaskBadge(targetTaskId, taskTitle);
    const projShort = project ? path.basename(String(project).replace(/\/+$/, "")) : "";
    const shortTaskTitle = String(taskTitle || "").replace(/^\[[^\]]+\](\[[^\]]+\])*\s*/g, "").trim().slice(0, 36);
    const titleHeader = badge
      ? `【${badge}】${projShort ? `${projShort} ` : ""}${badge}${shortTaskTitle ? ` ${shortTaskTitle}` : " 任务交付"} (${cleanName})`
      : `${cleanName}`;
    const lines = [
      titleHeader,
      targetTaskId
        ? `请帮我处理${project ? `项目 ${project} ` : ""}本地任务看板「${cleanSwarm}」中的唯一指定任务 #${targetTaskId}${badge ? `（${badge}）` : ""}${shortTaskTitle ? `：${shortTaskTitle}` : ""}，本次协同署名使用 ${cleanName}。`
        : `请帮我继续处理${project ? `项目 ${project} ` : ""}本地任务看板「${cleanSwarm}」中的开发任务，本次协同署名使用 ${cleanName}。`,
    ];
    if (cleanRole === "reviewer") {
      lines.push(
        `1. 先运行 \`/opt/homebrew/bin/swarmctl join${baseFlags} --role reviewer && /opt/homebrew/bin/swarmctl status${baseFlags}\` 查看待评审任务与共享说明；如果没有待评审项，直接回复并结束本轮。`,
        `2. 全程禁止对代码/文本调用内置 \`view_file\`，禁止 \`grep_search\` / \`list_dir\` / \`find_by_name\` 与空探 \`list_mcp\`，统一经 \`run_command\` 使用 \`/opt/homebrew/bin/gbatch\`（read / refs / sym / outline / check；查截图用 \`gbatch image <路径...>\`）检查改动与校验结果，确认通过后执行 \`swarmctl done${baseFlags} --task <id> --status done --summary "..."\`，如需退回则使用 \`--status todo\`。`,
        `3. 若仓库根目录存在 \`AGENTS.md\` / \`GEMINI.md\` / \`CLAUDE.md\`，请同时遵守其中规范，不顺手修改无关模块。`,
      );
    } else {
      const isolationRule =
        cleanIsolation === "worktree"
          ? `   - 【Worktree 隔离与分层校验】若 \`swarmctl claim\` 输出 \`WORKTREE ISOLATION: ACTIVE\` 与 \`WorktreePath: <dir>\`，**所有**代码阅读、编辑（\`gbatch\` / \`run_command\`）与测试校验都必须在 \`WorktreePath\` 内执行（**禁止**修改主项目根目录中的文件！）。执行 \`swarmctl done\` 时你的任务分支会自动提交并串行合流回主干；若返回 \`[SWARM_MERGE_CONFLICT]\`，在你的 worktree 内运行 \`git -C "<WorktreePath>" merge <baseBranch>\` 解决冲突、复跑验证后再重新执行 \`swarmctl done\`。并行任务在 worktree 内运行完整局部/包测试（若仓库存在 \`.devbox/devbox.py\`，可运行 \`python3 .devbox/devbox.py lint-files <files>\`），将全仓严格门禁（如 \`devbox.py check <slice-id> --strict\` 与 \`archive --recheck\`）留给最终集成/归档任务。`
          : `   - 【共享工作区与分层校验】当前看板为共享工作目录（shared）模式：**必须先用 \`swarmctl lock\` 严格锁定归属文件**再改码；仅运行归属文件范围内的局部单测/类型检查（若仓库存在 \`.devbox/devbox.py\`，仅运行 \`python3 .devbox/devbox.py lint-files <files>\`）；并发改码期间**严禁**运行全仓严格门禁（如 \`devbox.py check --strict\`），避免并发校验 TOCTOU 与队友编译冲突（将完整全仓校验与归档留给最终集成阶段）。`;
      lines.push(
        targetTaskId
          ? `1. 先运行 \`/opt/homebrew/bin/swarmctl claim${baseFlags} --task ${targetTaskId}\` 认领已为你预留的任务 #${targetTaskId}，并记下输出中的 \`ClaimToken\`（后续每次 \`lock\` / \`progress\` / \`done\` 必须附带 \`--claim-token <ClaimToken>\`）；如果输出包含 \`[SWARM_IDLE]\`、\`[SWARM_AGENT_BUSY]\`、\`[SWARM_ONE_TASK_LIMIT]\` 或提示该任务已被他人认领/完成，直接回复并结束本轮，严禁转抢其他任务。`
          : `1. 先运行 \`/opt/homebrew/bin/swarmctl claim${baseFlags}\` 认领 1 个待执行任务并查看共享设计说明，记下输出中的 \`ClaimToken\`（后续每次 \`lock\` / \`progress\` / \`done\` 必须附带 \`--claim-token <ClaimToken>\`）；如果输出包含 \`[SWARM_IDLE]\`、\`[SWARM_AGENT_BUSY]\` 或 \`[SWARM_ONE_TASK_LIMIT]\`，直接回复结束本轮即可。`,
        `2. 编辑源码前先运行 \`/opt/homebrew/bin/swarmctl lock${baseFlags} --task <id> --claim-token <ClaimToken> <文件路径...>\` 登记要修改的文件。`,
        isolationRule,
        `3. 严禁调用内置 \`view_file\`（代码/文本）、\`grep_search\` / \`list_dir\` / \`find_by_name\`（避免云端上传与大仓检索超时）：代码阅读/检索/符号定位/校验统一通过 \`run_command\` 调用 \`/opt/homebrew/bin/gbatch\`（read / refs / tree / sym / outline / check）；改码按形态选工具（单文件含引号/反斜杠/模板字符串/正则或多处改动优先用原生 \`multi_replace_file_content\` / \`replace_file_content\` / \`write_to_file\`，禁止写 \`python3 - <<'PY' .replace()\` 改码脚本；跨文件或须原子生效用 \`gbatch patch\`）；查看截图使用 \`/opt/homebrew/bin/gbatch image <图片路径...>\`（本地离线 Apple Vision OCR + 视觉诊断）；若仓库根目录存在 \`AGENTS.md\` / \`GEMINI.md\` / \`CLAUDE.md\`，请同时遵守其中规范，不顺手修改无关模块。`,
        `   - 提速纪律：同一轮只发 1 个 run_command（App 会把并发命令串行排队），把只读/改/测合并成一次 \`/opt/homebrew/bin/gbatch batch\`（JSON steps：read/refs/sym/outline/run 并行、patch 原子、check 收尾）；构建/测试转后台时调用 command_status 并设 WaitDurationSeconds=45，禁止短间隔轮询，禁止调用 list_mcp。`,
        `4. 结单与独立审查铁律：${
          requireReview
            ? `【本看板已开启强制必审门禁】本地双门禁（测试 + 静态检查）全绿后，**严禁直接结单**！必须先调用可读取本地目录的外部 Harness（按当前已启用的本地外部 Harness Skill / CLI / 工具协议执行，**严禁使用内置云端子代理**）执行只读独立审查（传入工作区路径、任务 AC、改动文件范围与真实门禁退出码，并显式要求只读不得改码）拿到 \`VERDICT: PASS\`（若为 \`PASS_WITH_MINOR_FIXES\` 则原地修完 Minor 并复跑绿灯；严禁用本窗自审或内置子代理顶替），随后运行 \`/opt/homebrew/bin/swarmctl done${baseFlags} --task <id> --claim-token <ClaimToken> --review PASS --review-ref <外部审查会话或任务ID> --summary "<改动说明、验证退出码与审查结论>"\` 提交结单；缺少有效 \`--review\` / \`--review-ref\` 会被直接拒单（exit 1）。`
            : `验证通过后，若看板说明/技能要求独立审查（或 \`claim\` 输出提示 \`REVIEW GATE: REQUIRED\`），须先调用可读取本地目录的外部 Harness（按当前已启用的本地外部 Harness Skill / CLI / 工具协议执行，**禁止内置云端子代理**）执行只读独立审查拿到 \`VERDICT: PASS\`（或修完 Minor 复跑绿灯）并带 \`--review PASS --review-ref <外部审查会话或任务ID>\`；随后运行 \`/opt/homebrew/bin/swarmctl done${baseFlags} --task <id> --claim-token <ClaimToken> --summary "<改动说明与验证退出码>"\` 提交结单。`
        }看到 \`[SWARM_DONE]\` 回执才算完成；结束本轮前最后一个动作必须是这条 swarmctl done（或 --status todo/blocked），禁止只写总结汇报而不结单。若任何 \`swarmctl\` 命令返回 \`[SWARM_NOT_ASSIGNEE]\` 或 \`[SWARM_STALE_CLAIM]\`（说明任务已交接给其他窗口），必须立即停止修改文件与合并操作并结束本轮。**【一窗一任务铁律】本会话严格只允许完成这 1 个任务：看到 \`[SWARM_DONE]\` 回执后必须立即总结并停止本回合，绝对禁止再次调用 \`swarmctl claim\` 认领第二个任务（防止长上下文触发 POLICY_DECISION_DENY；后续任务由干净新窗接力）。**`,
        `5. 跨代理协作消息（保持看板 Conversations 有效互通）：改动公共接口/Schema/导出符号、踩到影响并行或下游任务的坑、或需要给后续波次留交接提醒时，运行 \`/opt/homebrew/bin/swarmctl msg${baseFlags} --to "*" --text "<简短契约/踩坑提醒>"\`（或在结单时直接附带 \`--broadcast "<提醒>"\`）；\`claim\` / \`lock\` / \`progress\` 输出中若附带 \`Unread messages\`，必须优先阅读并遵守队友约定。`,
        `6. 异常停靠与接力铁律（严格区分三类场景）：`,
        `   - 本机命令通道临时断连，或窗口仍健康仅触及单回合 120 步上限 → 保持 \`in_progress\`（不要解锁、不要标 blocked），简洁列出检查点并请回复「继续」由 Supervisor 原地续跑；`,
        `   - 上下文已压缩/过长触顶，或触发单会话策略误拦（POLICY_DECISION_DENY）需要换干净新窗接力 →`,
        `     (a) 若 \`swarmctl\` 仍可执行：立即运行 \`swarmctl done${baseFlags} --task <id> --claim-token <ClaimToken> --status todo --summary "【检查点接力】触发 POLICY_DECISION_DENY/上下文触顶。已完成：...；worktree/commit：...；review_session：...；剩余与下一步：..."\`（自动保存 WIP commit、释放锁并退回 todo；严禁标 \`--status blocked\`！）；`,
        `     (b) 无论 \`swarmctl done\` 是否成功（尤其当连 \`swarmctl\` 也被 POLICY_DECISION_DENY 拦截时，立刻停手不要重试），必须在回复**最末尾**附带标准交接块（Supervisor / AX Bridge 会自动提取该块并开干净新窗携带上下文无缝续接，人工也可一键复制）：`,
        `\`\`\`text\n<<<SWARM_HANDOFF>>>\ntask: #<id>\nworktree: <WorktreePath 或主仓路径>\nreview_session: <外部审查 --session / job_id，无则写 none>\ncompleted: <已完成要点与门禁结果>\nnext: <新窗口认领后要直接执行的精确下一步命令与结单条件>\n<<<END_SWARM_HANDOFF>>>\n\`\`\``,
        `   - 仅当遇到真实外部阻塞（需求/架构分歧需人工决策、无法安全合并的实质冲突、外部凭证/服务缺失）时，才使用 \`swarmctl done${baseFlags} --task <id> --claim-token <ClaimToken> --status blocked --summary "..."\`（后续若由新窗口接管该 blocked 任务，新窗直接执行 \`swarmctl claim ... --task <id> --takeover\` 即可原子存 WIP、清旧锁并接管，无需手动退回 todo）。`,
      );
    }
    if (focus && String(focus).trim()) {
      lines.push(`补充说明：${String(focus).trim().slice(0, 1400)}`);
    }
    return lines.join("\n");
  }

  const swarmPart = `, swarm="${cleanSwarm}"`;
  const projectPart = project ? `, project="${project}"` : "";
  const lines = [
    `You are a ${cleanRole.toUpperCase()} ("${cleanName}") on local Swarm Board "${cleanSwarm}".`,
    `1. Immediately call swarm_join(name="${cleanName}", role="${cleanRole}"${swarmPart}${projectPart}) and follow the playbook it returns.`,
    `2. Pass agent="${cleanName}"${swarmPart}${projectPart} on EVERY subsequent swarm tool call so concurrent swarms and local chats never mix identities.`,
  ];
  if (cleanRole === "reviewer") {
    lines.push(
      `3. Call note_get() to read shared contracts, then loop on task_list(status="review") / swarm_inbox to inspect finished work (diffs & verification results) and approve or return tasks.`,
    );
  } else {
    lines.push(
      `3. Call note_get() to read shared plans/contracts, then call task_claim() to claim your task, lock owned files with file_lock, implement and verify locally inside ${project || "the swarm project folder"}, update progress with task_update, and keep claiming tasks until the manager calls swarm_finish.`,
    );
  }
  if (focus && String(focus).trim()) {
    lines.push(`Focus / assignment hint: ${String(focus).trim()}`);
  }
  lines.push(`Work autonomously without pausing for plan approval; send any questions to the manager via message_send.`);
  return lines.join("\n");
}

export function remediationForCode(code) {
  switch (code) {
    case "SANDBOX_BLOCKED":
    case "SANDBOX_OR_IPC_BLOCKED":
      return "This process is inside a macOS Seatbelt sandbox that blocks Accessibility/WindowServer/Pasteboard IPC. Run `swarm-launch` directly from your Mac Terminal (outside the app sandbox).";
    case "ACCESSIBILITY_NOT_GRANTED":
      return "Enable macOS Accessibility permission for your Terminal app (e.g. Terminal / iTerm / Warp) in System Settings -> Privacy & Security -> Accessibility, then re-run `swarm-launch`.";
    case "GEMINI_NOT_RUNNING":
      return "Launch Gemini.app first, then retry or paste the fallback prompts below.";
    case "TARGET_GEMINI_NOT_RUNNING":
      return "Specified target Gemini instance is not running or closed. Re-select a running Gemini instance in Swarm Dashboard or launch that Gemini.app.";
    case "TARGET_APP_NOT_ATTACHED":
      return "GeminiAXBridge has not attached to Gemini.app (e.g. auto-clicker is paused). Resume auto-click in MacAXAutoClicker menu bar if needed.";
    case "LAUNCHER_BINARY_MISSING":
      return "Compile macos_launcher.swift to /opt/homebrew/lib/gemini-mcp/bin/swarm-window-launcher or set SWARM_LAUNCHER_BIN.";
    case "UNSUPPORTED_PLATFORM":
      return "Desktop window auto-launching is only supported on macOS (darwin). Paste the fallback prompts below manually.";
    case "FRONTMOST_CHECK_FAILED":
    case "FRONTMOST_LOST":
      return "Do not switch apps while launching (takes ~1–2s); aborted safely so nothing was pasted into another app.";
    case "USER_KEYBOARD_ACTIVE":
      return "Keyboard activity was detected (key held down or input within 5s); deferred automatically so typing or voice push-to-talk is never interrupted.";
    default:
      return null;
  }
}

function buildLauncherOutcome(parsed, prompts) {
  const ok = Boolean(parsed?.ok);
  const rawErr = parsed?.error ? String(parsed.error).trim() : "";
  const code = parsed?.code || (ok ? "OK" : (rawErr ? rawErr.toUpperCase() : "FAILED"));
  const message = parsed?.message || rawErr || "";
  return {
    ok,
    code,
    message,
    remediation: ok ? null : remediationForCode(code),
    geminiPid: parsed?.geminiPid ?? null,
    geminiAppName: parsed?.geminiAppName ?? null,
    returnedToPreviousChat: Boolean(parsed?.returnedToPreviousChat),
    results: Array.isArray(parsed?.results) ? parsed.results : [],
    prompts,
  };
}

function defaultRunBinary(binPath, args, stdinText, timeoutMs = 30_000) {
  return new Promise((resolve) => {
    const child = spawn(binPath, args, { stdio: ["pipe", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    let settled = false;
    const finish = (res) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve(res);
    };
    const timer = setTimeout(() => {
      try {
        child.kill("SIGKILL");
      } catch {}
      finish({ exitCode: 124, stdout, stderr: `${stderr}\nLauncher timed out after ${timeoutMs}ms`.trim() });
    }, timeoutMs);

    child.stdout.on("data", (d) => {
      stdout += String(d);
    });
    child.stderr.on("data", (d) => {
      stderr += String(d);
    });
    child.on("error", (err) => {
      finish({ exitCode: 127, stdout, stderr: err.message });
    });
    child.on("close", (code) => {
      finish({ exitCode: code ?? 1, stdout, stderr });
    });
    if (stdinText !== undefined && stdinText !== null) {
      child.stdin.write(stdinText);
    }
    child.stdin.end();
  });
}

function parseJsonSafe(raw) {
  const trimmed = String(raw || "").trim();
  if (!trimmed) return null;
  try {
    return JSON.parse(trimmed);
  } catch {
    const lines = trimmed.split("\n").map((l) => l.trim()).filter(Boolean);
    for (let i = lines.length - 1; i >= 0; i--) {
      try {
        return JSON.parse(lines[i]);
      } catch {}
    }
    return null;
  }
}

export function normalizeTargetGemini(raw) {
  if (!raw || typeof raw !== "object") return null;
  const rawPid = Number(raw.pid ?? raw.targetPid ?? raw.target_pid);
  const pid = Number.isInteger(rawPid) && rawPid > 0 ? rawPid : null;
  const bundleId = String(raw.bundleId ?? raw.bundle_id ?? raw.targetBundleId ?? "").trim() || null;
  const bundlePath = String(raw.bundlePath ?? raw.bundle_path ?? raw.targetAppPath ?? "").trim() || null;
  const appName = String(raw.appName ?? raw.app_name ?? "").trim() || (bundlePath ? path.basename(bundlePath) : null);
  const localizedName = String(raw.localizedName ?? raw.localized_name ?? "").trim() || null;
  const openTitle = String(raw.openTitle ?? raw.open_title ?? "").trim() || "";
  if (!pid && !bundleId && !bundlePath && !appName) return null;
  return {
    pid,
    bundleId,
    bundlePath,
    appName,
    localizedName,
    openTitle,
  };
}

export function normalizeBridgeAttachedInstances(bridgeHealth) {
  const list = Array.isArray(bridgeHealth?.attached_instances) ? bridgeHealth.attached_instances : [];
  const out = [];
  const seenPids = new Set();
  for (const item of list) {
    const norm = normalizeTargetGemini(item);
    if (!norm?.pid || seenPids.has(norm.pid)) continue;
    seenPids.add(norm.pid);
    out.push({
      ...norm,
      frontmost: Boolean(item.frontmost),
      openConversationId: String(item.open_conversation_id ?? item.openConversationId ?? "").trim(),
      source: "ax_bridge",
    });
  }
  return out;
}

function defaultRunExec(cmd, args, timeoutMs = 2500) {
  return new Promise((resolve) => {
    execFile(cmd, args, { timeout: timeoutMs }, (err, stdout = "", stderr = "") => {
      resolve({ ok: !err, stdout: String(stdout), stderr: String(stderr) });
    });
  });
}

function readBundleIdFromPlistSync(bundlePath) {
  if (!bundlePath) return null;
  try {
    const plistPath = path.join(bundlePath, "Contents", "Info.plist");
    if (!fs.existsSync(plistPath)) return null;
    const text = fs.readFileSync(plistPath).toString("utf8");
    const m = /<key>CFBundleIdentifier<\/key>\s*<string>([^<]+)<\/string>/.exec(text);
    return m ? m[1].trim() : null;
  } catch {
    return null;
  }
}

export async function detectRunningGeminiInstances({
  bridgeHealth = null,
  runExec = null,
  platform = process.platform,
} = {}) {
  const fromBridge = normalizeBridgeAttachedInstances(bridgeHealth);
  if (fromBridge.length > 0) {
    return fromBridge;
  }
  if (platform !== "darwin") return [];

  const execFn = runExec || defaultRunExec;
  const r = await execFn("/bin/ps", ["-axo", "pid=,comm="], 2500);
  if (!r?.stdout) return [];

  const out = [];
  const seenPids = new Set();
  for (const rawLine of String(r.stdout).split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line) continue;
    const m = /^(\d+)\s+(.+)$/.exec(line);
    if (!m) continue;
    const pid = Number(m[1]);
    const comm = m[2].trim();
    if (!Number.isInteger(pid) || pid <= 0 || seenPids.has(pid)) continue;
    const low = comm.toLowerCase();
    if (
      low.includes(".appex/") ||
      low.includes("/contents/helpers/") ||
      low.includes("/contents/plugins/") ||
      low.includes("/contents/xpcservices/") ||
      low.includes("/contents/frameworks/")
    ) {
      continue;
    }
    const appMatch = /^(.+?\.app)\/Contents\/MacOS\/([^/]+)$/i.exec(comm);
    if (!appMatch) continue;
    const bundlePath = appMatch[1];
    const execName = path.basename(appMatch[2]).toLowerCase();
    const appBase = path.basename(bundlePath);
    if (execName !== "gemini" && !/^gemini/i.test(appBase)) continue;
    let bundleId = readBundleIdFromPlistSync(bundlePath);
    if (!bundleId) {
      const plistRes = await execFn("/usr/bin/plutil", ["-extract", "CFBundleIdentifier", "raw", "-o", "-", path.join(bundlePath, "Contents", "Info.plist")], 1200);
      if (plistRes?.ok && plistRes.stdout?.trim()) {
        bundleId = plistRes.stdout.trim();
      }
    }
    seenPids.add(pid);
    out.push({
      pid,
      bundleId: bundleId || null,
      bundlePath,
      appName: appBase,
      localizedName: appBase.replace(/\.app$/i, ""),
      frontmost: false,
      openTitle: "",
      openConversationId: "",
      source: "ps",
    });
  }
  return out.sort((a, b) => {
    const pa = a.bundlePath || "";
    const pb = b.bundlePath || "";
    if (pa !== pb) return pa.localeCompare(pb);
    return a.pid - b.pid;
  });
}

export function resolveTargetGeminiSpec(savedTarget, liveInstances = []) {
  const bound = normalizeTargetGemini(savedTarget);
  if (!bound) {
    return {
      auto: true,
      bound: false,
      missing: false,
      targetPid: null,
      targetBundleId: null,
      targetAppPath: null,
      matchedBy: "auto",
      instance: null,
    };
  }
  const list = Array.isArray(liveInstances) ? liveInstances : [];
  if (bound.pid) {
    const byPid = list.find((inst) => Number(inst?.pid) === bound.pid);
    if (byPid) {
      return {
        auto: false,
        bound: true,
        missing: false,
        targetPid: Number(byPid.pid),
        targetBundleId: byPid.bundleId || bound.bundleId || null,
        targetAppPath: byPid.bundlePath || bound.bundlePath || null,
        matchedBy: "pid",
        instance: byPid,
      };
    }
  }
  if (bound.bundlePath) {
    const normWanted = path.resolve(bound.bundlePath);
    const matches = list.filter((inst) => inst?.bundlePath && path.resolve(inst.bundlePath) === normWanted);
    if (matches.length === 1) {
      const hit = matches[0];
      return {
        auto: false,
        bound: true,
        missing: false,
        targetPid: Number(hit.pid),
        targetBundleId: hit.bundleId || bound.bundleId || null,
        targetAppPath: hit.bundlePath || bound.bundlePath,
        matchedBy: "bundle_path",
        instance: hit,
      };
    }
  }
  if (bound.bundleId) {
    const bidLow = bound.bundleId.toLowerCase();
    const matches = list.filter((inst) => String(inst?.bundleId || "").toLowerCase() === bidLow);
    if (matches.length === 1) {
      const hit = matches[0];
      return {
        auto: false,
        bound: true,
        missing: false,
        targetPid: Number(hit.pid),
        targetBundleId: hit.bundleId || bound.bundleId,
        targetAppPath: hit.bundlePath || bound.bundlePath || null,
        matchedBy: "bundle_id",
        instance: hit,
      };
    }
  }
  if (bound.appName && !bound.bundlePath && !bound.bundleId && !bound.pid) {
    const nameLow = bound.appName.toLowerCase();
    const matches = list.filter((inst) => String(inst?.appName || "").toLowerCase() === nameLow);
    if (matches.length === 1) {
      const hit = matches[0];
      return {
        auto: false,
        bound: true,
        missing: false,
        targetPid: Number(hit.pid),
        targetBundleId: hit.bundleId || null,
        targetAppPath: hit.bundlePath || null,
        matchedBy: "app_name",
        instance: hit,
      };
    }
  }
  return {
    auto: false,
    bound: true,
    missing: true,
    targetPid: bound.pid || null,
    targetBundleId: bound.bundleId || null,
    targetAppPath: bound.bundlePath || null,
    matchedBy: "missing",
    instance: null,
  };
}

export async function probeDesktopLauncher(options = {}) {
  const platform = options.platform ?? process.platform;
  const binPath = options.binPath || process.env.SWARM_LAUNCHER_BIN || DEFAULT_LAUNCHER_BIN;
  const runBinary = options.runBinary || defaultRunBinary;

  if (platform !== "darwin") {
    return {
      ok: false,
      code: "UNSUPPORTED_PLATFORM",
      remediation: remediationForCode("UNSUPPORTED_PLATFORM"),
    };
  }
  if (!options.runBinary && !fs.existsSync(binPath)) {
    return {
      ok: false,
      code: "LAUNCHER_BINARY_MISSING",
      binPath,
      remediation: remediationForCode("LAUNCHER_BINARY_MISSING"),
    };
  }
  const r = await runBinary(binPath, ["--probe"], null, 10_000);
  const parsed = parseJsonSafe(r.stdout);
  if (!parsed) {
    return {
      ok: false,
      code: "PROBE_FAILED",
      message: r.stderr || r.stdout || `Launcher exited with code ${r.exitCode}`,
      remediation: remediationForCode("SANDBOX_OR_IPC_BLOCKED"),
    };
  }
  return {
    ...parsed,
    remediation: parsed.ok ? null : remediationForCode(parsed.code),
  };
}

export async function launchDesktopWorkers({
  workers,
  project = null,
  swarm = "default",
  mode = "mcp",
  autoSend = true,
  autoRename = false,
  requireTaskMode = true,
  returnToPreviousChat = true,
  requireReview = false,
  isolationMode = "worktree",
  ignoreKeyboardGuard = false,
  dryRun = false,
  targetPid = null,
  targetBundleId = null,
  targetAppPath = null,
  binPath = process.env.SWARM_LAUNCHER_BIN || DEFAULT_LAUNCHER_BIN,
  runBinary = null,
  platform = process.platform,
}) {
  if (!Array.isArray(workers) || workers.length === 0) {
    throw new Error(`Provide 1 to ${HARD_MAX_WORKERS} workers to launch.`);
  }
  if (workers.length > HARD_MAX_WORKERS) {
    throw new Error(`Scenario A launcher allows at most ${HARD_MAX_WORKERS} workers per call (got ${workers.length}).`);
  }

  const seen = new Set();
  const prepared = workers.map((w) => {
    const name = normalizeWorkerName(w?.name);
    if (!name) throw new Error("Each worker must have a non-empty name.");
    if (seen.has(name)) throw new Error(`Duplicate worker name "${name}" in launch batch.`);
    seen.add(name);
    const role = String(w?.role || "worker").trim().toLowerCase();
    if (!["worker", "reviewer"].includes(role)) {
      throw new Error(`Invalid role "${role}" for "${name}". Only "worker" or "reviewer" is allowed.`);
    }
    const prompt = buildWorkerLaunchPrompt({
      name,
      role,
      project,
      swarm,
      focus: w?.focus,
      mode: w?.mode || mode,
      requireReview: w?.requireReview ?? requireReview,
      isolationMode: w?.isolationMode ?? isolationMode,
      taskId: w?.taskId ?? null,
      taskTitle: w?.taskTitle ?? null,
    });
    return { name, role, prompt };
  });

  if (dryRun && !runBinary) {
    return {
      ok: true,
      code: "DRY_RUN_OK",
      message: `Dry run validated ${prepared.length} worker(s). No desktop UI actions were executed.`,
      remediation: null,
      returnedToPreviousChat: false,
      results: prepared.map((w) => ({
        name: w.name,
        status: "dry_run",
        taskModeConfirmed: requireTaskMode,
        connectedFolderDetected: false,
        pasted: false,
        submitted: false,
        note: "Dry run only.",
      })),
      prompts: prepared,
    };
  }

  if (platform !== "darwin") {
    return {
      ok: false,
      code: "UNSUPPORTED_PLATFORM",
      message: `Auto-launching Gemini windows is only supported on macOS (current: ${platform}).`,
      remediation: remediationForCode("UNSUPPORTED_PLATFORM"),
      returnedToPreviousChat: false,
      results: [],
      prompts: prepared,
    };
  }

  if (!runBinary && !fs.existsSync(binPath)) {
    return {
      ok: false,
      code: "LAUNCHER_BINARY_MISSING",
      message: `Launcher binary not found at ${binPath}.`,
      remediation: remediationForCode("LAUNCHER_BINARY_MISSING"),
      returnedToPreviousChat: false,
      results: [],
      prompts: prepared,
    };
  }

  const cleanTargetPid = Number.isInteger(Number(targetPid)) && Number(targetPid) > 0 ? Number(targetPid) : null;
  const payload = {
    workers: prepared.map((w) => ({ name: w.name, prompt: w.prompt })),
    autoSend: Boolean(autoSend),
    autoRename: Boolean(autoRename),
    requireTaskMode: Boolean(requireTaskMode),
    returnToPreviousChat: Boolean(returnToPreviousChat),
    projectBasename: project ? path.basename(project) : null,
    projectPath: project ? path.resolve(project) : null,
    ignoreKeyboardGuard: Boolean(ignoreKeyboardGuard),
    dryRun: Boolean(dryRun),
    ...(cleanTargetPid ? { targetPid: cleanTargetPid } : {}),
    ...(targetBundleId ? { targetBundleId: String(targetBundleId) } : {}),
    ...(targetAppPath ? { targetAppPath: String(targetAppPath) } : {}),
  };

  const runner = runBinary || defaultRunBinary;
  const timeoutMs = Math.max(45_000, prepared.length * 16_000);
  const r = await runner(binPath, ["--launch"], JSON.stringify(payload), timeoutMs);
  let parsed = parseJsonSafe(r.stdout);
  // When running under launchd (/usr/local/bin/node lacks macOS TCC Accessibility), proxy through GeminiAXBridge's authorized local AX Bridge.
  if (!runBinary && (!parsed || parsed.code === "ACCESSIBILITY_NOT_GRANTED" || parsed.code === "SANDBOX_BLOCKED")) {
    const bridged = await tryLaunchViaAxBridge(payload, timeoutMs + 10_000);
    if (bridged) parsed = bridged;
  }
  if (!parsed) {
    const code = /not permitted|operation not permitted|sandbox/i.test(r.stderr)
      ? "SANDBOX_OR_IPC_BLOCKED"
      : "LAUNCHER_EXEC_FAILED";
    return {
      ok: false,
      code,
      message: r.stderr || r.stdout || `Launcher exited with code ${r.exitCode} without JSON output.`,
      remediation: remediationForCode(code),
      returnedToPreviousChat: false,
      results: [],
      prompts: prepared,
    };
  }

  return buildLauncherOutcome(parsed, prepared);
}

export async function launchManagerCloseoutWindow({
  name,
  project = null,
  swarm = "default",
  briefing = "",
  reason = "",
  autoSend = true,
  autoRename = false,
  requireTaskMode = true,
  returnToPreviousChat = true,
  ignoreKeyboardGuard = false,
  dryRun = false,
  targetPid = null,
  targetBundleId = null,
  targetAppPath = null,
  binPath = process.env.SWARM_LAUNCHER_BIN || DEFAULT_LAUNCHER_BIN,
  runBinary = null,
  platform = process.platform,
}) {
  const cleanName = normalizeWorkerName(name || `${swarm}-mgr-1`);
  const prompt = buildManagerCloseoutPrompt({ name: cleanName, project, swarm, briefing, reason });
  const prepared = [{ name: cleanName, role: "manager", prompt }];

  if (dryRun && !runBinary) {
    return {
      ok: true,
      code: "DRY_RUN_OK",
      message: `Dry run validated manager closeout "${cleanName}".`,
      remediation: null,
      returnedToPreviousChat: false,
      results: [{ name: cleanName, status: "dry_run", taskModeConfirmed: requireTaskMode, connectedFolderDetected: false, pasted: false, submitted: false, note: "Dry run only." }],
      prompts: prepared,
    };
  }
  if (platform !== "darwin") {
    return {
      ok: false,
      code: "UNSUPPORTED_PLATFORM",
      message: `Auto-launching Gemini windows is only supported on macOS (current: ${platform}).`,
      remediation: remediationForCode("UNSUPPORTED_PLATFORM"),
      returnedToPreviousChat: false,
      results: [],
      prompts: prepared,
    };
  }
  if (!runBinary && !fs.existsSync(binPath)) {
    return {
      ok: false,
      code: "LAUNCHER_BINARY_MISSING",
      message: `Launcher binary not found at ${binPath}.`,
      remediation: remediationForCode("LAUNCHER_BINARY_MISSING"),
      returnedToPreviousChat: false,
      results: [],
      prompts: prepared,
    };
  }

  const cleanTargetPid = Number.isInteger(Number(targetPid)) && Number(targetPid) > 0 ? Number(targetPid) : null;
  const payload = {
    workers: [{ name: cleanName, prompt }],
    autoSend: Boolean(autoSend),
    autoRename: Boolean(autoRename),
    requireTaskMode: Boolean(requireTaskMode),
    returnToPreviousChat: Boolean(returnToPreviousChat),
    projectBasename: project ? path.basename(project) : null,
    projectPath: project ? path.resolve(project) : null,
    ignoreKeyboardGuard: Boolean(ignoreKeyboardGuard),
    dryRun: Boolean(dryRun),
    ...(cleanTargetPid ? { targetPid: cleanTargetPid } : {}),
    ...(targetBundleId ? { targetBundleId: String(targetBundleId) } : {}),
    ...(targetAppPath ? { targetAppPath: String(targetAppPath) } : {}),
  };

  const runner = runBinary || defaultRunBinary;
  const r = await runner(binPath, ["--launch"], JSON.stringify(payload), 45_000);
  let parsed = parseJsonSafe(r.stdout);
  if (!runBinary && (!parsed || parsed.code === "ACCESSIBILITY_NOT_GRANTED" || parsed.code === "SANDBOX_BLOCKED")) {
    const bridged = await tryLaunchViaAxBridge(payload, 55_000);
    if (bridged) parsed = bridged;
  }
  if (!parsed) {
    const code = /not permitted|operation not permitted|sandbox/i.test(r.stderr)
      ? "SANDBOX_OR_IPC_BLOCKED"
      : "LAUNCHER_EXEC_FAILED";
    return {
      ok: false,
      code,
      message: r.stderr || r.stdout || `Launcher exited with code ${r.exitCode} without JSON output.`,
      remediation: remediationForCode(code),
      returnedToPreviousChat: false,
      results: [],
      prompts: prepared,
    };
  }

  return buildLauncherOutcome(parsed, prepared);
}

export function formatLaunchOutcome(res) {
  const lines = [
    `Desktop worker launch: ${res.ok ? "OK" : `FAILED (${res.code})`}`,
    res.message,
  ];
  if (res.remediation) {
    lines.push("", `Action required: ${res.remediation}`);
  }
  if (res.results?.length) {
    lines.push("", "Per-worker status:");
    for (const item of res.results) {
      const flags = [
        `status=${item.status}`,
        `taskMode=${item.taskModeConfirmed ? "yes" : "no"}`,
        `folderPill=${item.connectedFolderDetected ? "yes" : "no"}`,
        `pasted=${item.pasted ? "yes" : "no"}`,
        `submitted=${item.submitted ? "yes" : "no"}`,
        ...(item.renamed ? ["renamed=yes"] : []),
      ].join(", ");
      lines.push(`- ${item.name}: ${flags}${item.note ? ` — ${item.note}` : ""}`);
    }
  }
  if (res.returnedToPreviousChat) {
    lines.push("", "Returned Gemini focus back to your previous manager conversation.");
  }
  const needManual = !res.ok || res.results.some((x) => !x.submitted);
  if (needManual && res.prompts?.length) {
    lines.push("", "Fallback copy-ready prompts (if any worker did not start automatically):");
    for (const p of res.prompts) {
      lines.push("", `--- ${p.name} (${p.role}) ---`, p.prompt);
    }
  }
  return lines.filter((l) => l !== undefined && l !== null).join("\n");
}
