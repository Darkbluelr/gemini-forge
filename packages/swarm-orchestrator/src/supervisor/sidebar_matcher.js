// Sidebar entry matching, board title tokenization, and renamed blue-dot discovery.

function escapeRegExp(s) {
  return String(s).replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

export function extractBoardTitleTokens(swarmName, projectName = "") {
  const sw = String(swarmName || "").trim().toLowerCase();
  if (!sw || sw === "default") return [];
  let cleaned = sw;
  const proj = String(projectName || "").trim().toLowerCase();
  if (proj && proj.length >= 2) {
    cleaned = cleaned.replace(new RegExp(escapeRegExp(proj), "gi"), " ");
  }
  cleaned = cleaned
    .replace(/与|和|及|的|统一|终版|重构|项目|任务|开发|系统|架构|方案|执行|结项|设计|闭环|模式|功能/g, " ")
    .replace(/[-_/\s·•()（）【】[\]]+/g, " ")
    .trim();
  if (!cleaned) return [sw];
  const tokens = [];
  for (const part of cleaned.split(/\s+/)) {
    if (!part) continue;
    // Separate ASCII runs and CJK runs so "agent内核" becomes ["agent", "内核"]
    const matches = part.match(/[a-z0-9]{2,}|[\u4e00-\u9fff]{2,}/g) || [];
    for (const m of matches) {
      if (m.length >= 2) tokens.push(m);
    }
  }
  return [...new Set(tokens)];
}

export function sidebarTitleMatchesBoard(title, swarmName, projectName = "") {
  const sw = String(swarmName || "").trim().toLowerCase();
  const tLow = String(title || "").trim().toLowerCase();
  if (!tLow || !sw || sw === "default") return false;
  if (tLow.startsWith(`${sw}-`) || tLow.includes(sw)) return true;
  const tokens = extractBoardTitleTokens(sw, projectName);
  if (!tokens.length) return false;
  const matched = tokens.filter((tok) => tLow.includes(tok));
  if (tokens.length === 1) return matched.length === 1 && tokens[0].length >= 2;
  // Require all tokens when there are 2 core tokens (e.g. "错误"+"视觉"), or >= 60% when 3+
  const need = tokens.length === 2 ? 2 : Math.ceil(tokens.length * 0.6);
  return matched.length >= need;
}

export function sidebarHasStreamingForBoard(sidebarEntries, state, ops, knownWorkers) {
  const mappedIds = new Set(Object.values(ops?.conversationIdByAgent || {}).filter(Boolean));
  const projectName = String(state?.project || "").replace(/[/\\]+$/, "").split(/[/\\]/).pop() || "";
  return (sidebarEntries || []).some((e) => {
    if (!e?.is_in_progress) return false;
    if (mappedIds.has(e.id)) return true;
    const tLow = String(e.title || "").trim().toLowerCase();
    if (!tLow) return false;
    if (knownWorkers?.has(tLow)) return true;
    if (sidebarTitleMatchesBoard(tLow, state?.swarm, projectName)) return true;
    return false;
  });
}

export function textMentionsTaskId(text, taskId) {
  const raw = String(text || "");
  const idStr = String(taskId ?? "").trim();
  if (!raw || !/^\d+$/.test(idStr)) return false;
  const num = Number(idStr);
  const padded = num < 10 ? `0?${num}` : String(num);
  const re = new RegExp(
    `(?:(?<!\\d)#0?${num}(?!\\d)|(?<![a-z0-9])t${padded}(?!\\d)|--task\\s+${num}(?!\\d)|(?:task|任务)\\s*#?0?${num}(?!\\d))`,
    "i",
  );
  return re.test(raw);
}

function titleMentionsOtherTaskOnly(title, taskId) {
  if (taskId == null) return false;
  if (textMentionsTaskId(title, taskId)) return false;
  const raw = String(title || "");
  return /(?<!\d)#0?\d+(?!\d)|(?<![a-z0-9])t0?\d+(?!\d)/i.test(raw);
}

export function findRenamedBlueDotCandidates(
  entries,
  swarmName,
  conversationIdByAgent = {},
  maxCandidates = 6,
  opts = {},
) {
  const sw = String(swarmName || "").trim().toLowerCase();
  if (!sw || sw === "default") return [];
  const cap = Math.max(1, Number(maxCandidates) || 6);
  const includeStopped = Boolean(opts?.includeStopped);
  const maxScan = Math.max(cap, Number(opts?.maxScan) || 60);
  const taskId = opts?.taskId ?? null;
  const projectName = String(opts?.projectName || "");
  const stem = sw.length >= 5 ? sw.slice(0, Math.min(6, sw.length)) : sw;
  const usedIds = new Set(Object.values(conversationIdByAgent || {}).filter(Boolean).map((id) => String(id)));

  const readyTaskHits = [];
  const readyBoardHits = [];
  const stoppedTaskHits = [];
  const stoppedBoardHits = [];

  for (const e of (entries || []).slice(0, maxScan)) {
    if (!e || e.is_in_progress || e.is_flagged) continue;
    if (!includeStopped && !e.is_ready) continue;
    if (e.id && usedIds.has(String(e.id))) continue;
    const tRaw = String(e.title || "").trim();
    const tLow = tRaw.toLowerCase();
    if (!tLow) continue;
    // Skip chats that explicitly belong to a named worker/mgr/rev suffix (like xxx-w2 or xxx-mgr-1)
    if (/-(?:w\d+|mgr-\d+|rev\d+)(?=$|[^a-z0-9])/i.test(tLow)) continue;
    if (titleMentionsOtherTaskOnly(tRaw, taskId)) continue;

    const matchesBoard =
      tLow.includes(sw) ||
      (stem.length >= 4 && tLow.includes(stem)) ||
      sidebarTitleMatchesBoard(tLow, swarmName, projectName);
    if (!matchesBoard) continue;

    const matchesTask = taskId != null && textMentionsTaskId(tRaw, taskId);
    if (e.is_ready) {
      if (matchesTask) readyTaskHits.push(e);
      else readyBoardHits.push(e);
      if (!includeStopped && taskId == null && readyBoardHits.length >= cap) break;
    } else if (includeStopped) {
      if (matchesTask) stoppedTaskHits.push(e);
      else stoppedBoardHits.push(e);
    }
  }

  return [...readyTaskHits, ...readyBoardHits, ...stoppedTaskHits, ...stoppedBoardHits].slice(0, cap);
}

function titleContainsExactAgent(title, targetLower) {
  const t = String(title || "").trim().toLowerCase();
  if (!t || !targetLower) return false;
  if (t === targetLower) return true;
  const re = new RegExp(`(^|[^a-z0-9_-])${escapeRegExp(targetLower)}($|[^a-z0-9_-])`, "i");
  return re.test(t);
}

function isWorkerAssignee(targetLower) {
  if (!targetLower) return false;
  if (/(?:-mgr(?:-\d+)?$|\bmanager\b|closeout|-rev\d*$|\breviewer\b)/i.test(targetLower)) return false;
  return /(?:^|-)w\d+$|^worker-\d+$/i.test(targetLower) || !/(?:mgr|manager|rev|reviewer)/i.test(targetLower);
}

function isRoleMismatchTitle(title, targetLower) {
  const tLow = String(title || "").trim().toLowerCase();
  if (!tLow || !targetLower) return false;
  // Strip target's own name first so a swarm whose name contains e.g. "收官" does not exclude its own worker
  const remainder = tLow.split(targetLower).join(" ");
  if (isWorkerAssignee(targetLower)) {
    if (/(?:-mgr(?:-\d+)?(?=$|[^a-z0-9])|-rev\d+(?=$|[^a-z0-9])|\b(?:manager|reviewer|closeout)\b|收官|审查|复审|终验|代码评审)/i.test(remainder)) {
      return true;
    }
  }
  return false;
}

export function matchSidebarForAssignee(entries, assignee, conversationIdByAgent = {}) {
  const list = Array.isArray(entries) ? entries : [];
  const raw = String(assignee || "").trim();
  const target = raw.toLowerCase();
  if (!target) {
    return { entry: null, matchedBy: "none", matchType: "none", offscreenMappedId: null };
  }

  let mappedId = conversationIdByAgent?.[raw] || conversationIdByAgent?.[target] || null;
  if (!mappedId && conversationIdByAgent && typeof conversationIdByAgent === "object") {
    for (const [k, v] of Object.entries(conversationIdByAgent)) {
      if (v && String(k || "").trim().toLowerCase() === target) {
        mappedId = v;
        break;
      }
    }
  }
  const byId = mappedId ? list.find((e) => e?.id === mappedId) : null;

  // Exclude any sidebar entry whose ID is already bound to a DIFFERENT agent from title/prefix/mention matching.
  const boundToOtherIds = new Set();
  for (const [agentName, cid] of Object.entries(conversationIdByAgent || {})) {
    if (!cid) continue;
    const normAgent = String(agentName || "").trim().toLowerCase();
    if (normAgent && normAgent !== target) {
      boundToOtherIds.add(String(cid));
    }
  }

  const isEligibleFallback = (e) => {
    if (!e) return false;
    if (e.id && boundToOtherIds.has(String(e.id))) return false;
    if (isRoleMismatchTitle(e.title, target)) return false;
    return true;
  };

  // Self-heal stale/mismatched conversationId: if a live streaming/flagged sidebar entry explicitly carries
  // this exact agent signature in its title (and isn't bound to another agent or a Manager/Reviewer chat)
  // while the mapped ID is missing or idle, prefer the live session!
  const liveMention = list.find(
    (e) => (e?.is_in_progress || e?.is_flagged) && isEligibleFallback(e) && titleContainsExactAgent(e.title, target),
  );
  if (liveMention && (!byId || (byId.id !== liveMention.id && !byId.is_in_progress && !byId.is_flagged))) {
    return {
      entry: liveMention,
      matchedBy: "live_title_rebind",
      matchType: "live_title_rebind",
      reboundFrom: byId?.id || mappedId || null,
      offscreenMappedId: null,
    };
  }

  if (byId) {
    return { entry: byId, matchedBy: "id", matchType: "id", offscreenMappedId: null };
  }

  // P0-3: When this agent has a pinned conversationId that is NOT present in the current sidebar snapshot,
  // NEVER fall through to title/mention/prefix matching (which risks hijacking another worker's chat).
  if (mappedId) {
    return {
      entry: null,
      matchedBy: "mapped_id_offscreen",
      matchType: "mapped_id_offscreen",
      offscreenMappedId: String(mappedId),
    };
  }

  const exact = list.find((e) => isEligibleFallback(e) && String(e.title || "").trim().toLowerCase() === target);
  if (exact) {
    return { entry: exact, matchedBy: "title", matchType: "title", offscreenMappedId: null };
  }

  const mention = list.find((e) => isEligibleFallback(e) && titleContainsExactAgent(e.title, target));
  if (mention) {
    return { entry: mention, matchedBy: "title_mention", matchType: "title_mention", offscreenMappedId: null };
  }

  const prefix = list.find((e) => {
    if (!isEligibleFallback(e)) return false;
    const t = String(e.title || "").trim().toLowerCase();
    if (!t) return false;
    // Direction 1: entry title starts with target followed by a strict non-alphanumeric boundary (blocks w1 -> w10/w11)
    if (t.startsWith(target)) {
      const nextChar = t[target.length];
      return nextChar === undefined || /[^a-z0-9]/i.test(nextChar);
    }
    // Direction 2: target starts with truncated entry title with a strict non-alphanumeric boundary
    // and without dropping the entire -wN / -mgr-N / -revN identity suffix (blocks w10 -> w1 and w1 -> boardName)
    if (t.length >= Math.min(target.length, 8) && target.startsWith(t)) {
      const nextChar = target[t.length];
      if (nextChar !== undefined && /[a-z0-9]/i.test(nextChar)) return false;
      const tail = target.slice(t.length);
      if (/^-(?:w\d+|mgr-\d+|rev\d+)$/i.test(tail)) return false;
      return true;
    }
    return false;
  });
  if (prefix) {
    return { entry: prefix, matchedBy: "prefix", matchType: "prefix", offscreenMappedId: null };
  }

  return { entry: null, matchedBy: "none", matchType: "none", offscreenMappedId: null };
}
