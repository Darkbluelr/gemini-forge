// Shared on-disk state for a swarm.
//
// Every coding agent (Claude Code, Codex, Antigravity, Cursor, ...) launches its
// own copy of this MCP server over stdio, so the processes never talk to each
// other directly. They coordinate through one JSON file per swarm, guarded by a
// cross-process lock (an atomic mkdir), and written atomically (tmp + rename).

import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const LOCK_STALE_MS = 10_000;
const LOCK_TIMEOUT_MS = 20_000;
const MAX_EVENTS = 1000;
const MAX_MESSAGES = 2000;

export const TASK_STATUSES = ["todo", "in_progress", "blocked", "review", "done", "cancelled"];

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

let cachedSwarmHome = null;

export function swarmHome() {
  if (process.env.SWARM_MCP_HOME) return process.env.SWARM_MCP_HOME;
  if (cachedSwarmHome) return cachedSwarmHome;
  const preferred = path.join(os.homedir(), ".swarm-mcp");
  try {
    fs.mkdirSync(preferred, { recursive: true });
    const probe = path.join(preferred, `.write-probe-${process.pid}`);
    fs.writeFileSync(probe, "");
    fs.unlinkSync(probe);
    cachedSwarmHome = preferred;
  } catch {
    const fallback = path.join(os.tmpdir(), "swarm-mcp-home");
    try {
      fs.mkdirSync(fallback, { recursive: true });
    } catch {
      // best-effort fallback when $HOME is denied by sandbox
    }
    cachedSwarmHome = fallback;
  }
  return cachedSwarmHome;
}

export function sanitizeSwarmName(name) {
  const clean = String(name || "default")
    .trim()
    .toLowerCase()
    .replace(/[^\p{L}\p{N}_-]+/gu, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 48)
    .replace(/-+$/g, "");
  return clean || "default";
}

function emptyState(swarm, project = null) {
  return {
    swarm,
    createdAt: new Date().toISOString(),
    goal: null,
    project, // set for boards that live in a project folder
    rev: 0,
    seq: { task: 0, message: 0, event: 0 },
    agents: {},
    tasks: [],
    messages: [],
    events: [],
    notes: {},
    locks: {},
  };
}

// ------------------------------------------------------------------ project boards
//
// A project's board lives in the project itself: <project root>/.swarm/<swarm>.json, created the first time
// swarm is used there. So each project has its own tasks and notes, and an older project's work can't leak
// into a new one. Agents with no project fall back to the global board in ~/.swarm-mcp.

export const BOARD_DIR = ".swarm";

/** If p is inside <repo>/.swarm/worktrees/<...>, strip everything from /.swarm/worktrees onward. */
function stripWorktreeSubpath(p) {
  const resolved = path.resolve(String(p));
  const m = resolved.match(/[\\/]\.swarm[\\/]worktrees(?:[\\/].*)?$/);
  if (m && m.index > 0) return resolved.slice(0, m.index);
  return resolved;
}

/**
 * The root a path belongs to: the nearest folder above it (or itself) that already has a board, else the
 * nearest git root, else the path itself. So an agent opened in a subfolder still finds the project's board.
 */
export function projectRoot(p) {
  if (!p) return null;
  const start = stripWorktreeSubpath(p);
  let gitRoot = null;
  for (let dir = start; ; dir = path.dirname(dir)) {
    if (fs.existsSync(path.join(dir, BOARD_DIR))) return dir;
    if (!gitRoot && fs.existsSync(path.join(dir, ".git"))) gitRoot = dir;
    if (path.dirname(dir) === dir) break;
  }
  return gitRoot || start;
}

/** The nearest folder at or above p that already has a board, or null. */
export function existingBoardRoot(p) {
  if (!p) return null;
  for (let dir = stripWorktreeSubpath(p); ; dir = path.dirname(dir)) {
    if (fs.existsSync(path.join(dir, BOARD_DIR))) return dir;
    if (path.dirname(dir) === dir) return null;
  }
}

const sameRoot = (a, b) => !!a && !!b && (process.platform === "win32" ? a.toLowerCase() === b.toLowerCase() : a === b);

/**
 * Open the board an agent should be on, so that agents of one project always meet, whatever their app reports.
 * Boards made before project boards existed sit in the global file with `project` set. The first time that
 * project's own board is opened while still empty, the global board moves into it, and the global file then
 * points there (movedTo). An agent that asks for the global board (its app doesn't say which folder it is in)
 * follows that pointer, or the old board's project, to the same place.
 */
export async function openBoard(swarm, project = null) {
  const store = new SwarmStore(swarm, { project });
  const global = store.root ? new SwarmStore(swarm) : store;
  const g = await global.view();
  if (!store.root) {
    const dest = g.movedTo || g.project;
    return dest && fs.existsSync(dest) ? openBoard(swarm, dest) : store;
  }
  if (g.movedTo || !sameRoot(g.project, store.project)) return store;
  const moved = await store.update((s) => {
    if (s.goal || s.tasks.length || s.messages.length) return false; // the project board is in use: leave both
    const here = s.agents;
    Object.assign(s, structuredClone(g), { project: store.project, movedFrom: global.file });
    s.agents = { ...here, ...g.agents };
    return true;
  });
  if (moved) await global.update((s) => void (s.movedTo = store.project));
  return store;
}

/** The global board after it moved into a project: that project's board. Anything else: unchanged. */
export async function followMove(store) {
  if (store.root) return store;
  const dest = await store.view((s) => s.movedTo);
  return dest && fs.existsSync(dest) ? new SwarmStore(store.swarm, { project: dest }) : store;
}

/** For a shell's current folder: the board root above it, else its git root, else null (use the global board). */
export function detectProject(p) {
  if (!p) return null;
  const start = stripWorktreeSubpath(p);
  const board = existingBoardRoot(start);
  if (board) return board;
  for (let dir = start; ; dir = path.dirname(dir)) {
    if (fs.existsSync(path.join(dir, ".git"))) return dir;
    if (path.dirname(dir) === dir) return null;
  }
}

const registryFile = () => path.join(swarmHome(), "projects.json");
const INTERNAL_HOME_FILES = new Set([
  "projects.json",
  "clients.json",
  "hooks-seen.json",
  "recent-launches.json",
  "update-check.json",
  "supervisor-active.json",
  "supervisor-cards.json",
  "supervisor-config.json",
  "supervisor-timeline.json",
]);

function isSafeProjectPath(p) {
  if (!p || typeof p !== "string") return false;
  const s = p.trim();
  if (!s || /[\r\n]/.test(s)) return false;
  if (s.includes("](http") || s.includes("http://") || s.includes("https://")) return false;
  return true;
}

function canonicalRoot(p) {
  const resolved = path.resolve(String(p));
  try {
    return fs.realpathSync(resolved).split(path.sep).join("/");
  } catch {
    return resolved.split(path.sep).join("/");
  }
}

function isTempLikeDir(p) {
  const norm = String(p || "").replace(/\\/g, "/");
  return norm === "/tmp" || norm === "/private/tmp" || norm.startsWith("/tmp/") || norm.startsWith("/private/tmp/") || norm.startsWith("/var/folders/");
}

/**
 * Discover sibling and standard workspace project directories containing a `.swarm/` folder.
 * Runs a shallow 1-level scan (<2ms) so projects created inside macOS Seatbelt sandboxes
 * (which cannot write ~/.swarm-mcp/projects.json) automatically appear in the dashboard.
 */
function discoverWorkspaceProjectRoots(seedRoots) {
  const discovered = new Map(); // canonical -> displayRoot
  const addRoot = (dir) => {
    if (!isSafeProjectPath(dir)) return;
    const boardDir = path.join(dir, BOARD_DIR);
    try {
      if (!fs.existsSync(boardDir) || !fs.statSync(boardDir).isDirectory()) return;
      const canon = canonicalRoot(dir);
      if (!discovered.has(canon)) discovered.set(canon, canon);
    } catch {
      // ignore unreadable path
    }
  };

  for (const r of seedRoots) addRoot(r);

  if (process.env.SWARM_DISABLE_WORKSPACE_SCAN === "1") {
    return [...discovered.values()];
  }

  const scanParents = new Set();
  const extraRaw = process.env.SWARM_SCAN_ROOTS || "";
  for (const seg of extraRaw.split(new RegExp(`[${path.delimiter === ";" ? ";" : ":" },]`))) {
    const clean = seg.trim().replace(/^~(?=$|[\\/])/, os.homedir());
    if (clean && isSafeProjectPath(clean)) scanParents.add(path.resolve(clean));
  }

  // Only scan user home / mounted volume defaults when NOT isolated by SWARM_MCP_HOME (keeps unit tests clean)
  const isolatedHome = Boolean(process.env.SWARM_MCP_HOME);
  if (!isolatedHome) {
    for (const r of discovered.values()) {
      const parent = path.dirname(r);
      if (parent && parent !== r && !isTempLikeDir(parent)) scanParents.add(parent);
    }
    const home = os.homedir();
    for (const name of ["Projects", "Code", "Workspace", "Dev", "Developer", "Desktop"]) {
      const cand = path.join(home, name);
      if (fs.existsSync(cand)) scanParents.add(cand);
    }
    if (process.platform === "darwin" && fs.existsSync("/Volumes")) {
      try {
        for (const vol of fs.readdirSync("/Volumes", { withFileTypes: true })) {
          if (vol.name.startsWith(".") || vol.name === "Macintosh HD") continue;
          const volProj = path.join("/Volumes", vol.name, "Projects");
          if (fs.existsSync(volProj)) scanParents.add(volProj);
        }
      } catch {
        // ignore unreadable /Volumes
      }
    }
  }

  for (const parent of scanParents) {
    try {
      const entries = fs.readdirSync(parent, { withFileTypes: true });
      for (const ent of entries) {
        if (ent.name.startsWith(".") || ent.name === "node_modules") continue;
        if (!isSafeProjectPath(ent.name)) continue;
        if (!ent.isDirectory() && !ent.isSymbolicLink()) continue;
        const child = path.join(parent, ent.name);
        if (fs.existsSync(path.join(child, BOARD_DIR))) {
          addRoot(child);
        }
      }
    } catch {
      // unreadable parent dir
    }
  }

  return [...discovered.values()];
}

/** Project boards seen on this machine (registry + live scan of known & workspace project .swarm/*.json), newest first. */
export function listProjects() {
  const byKey = new Map();
  const seedRoots = new Set();
  try {
    const raw = JSON.parse(fs.readFileSync(registryFile(), "utf8"));
    for (const [key, v] of Object.entries(raw || {})) {
      if (!isSafeProjectPath(v?.root) || !fs.existsSync(path.join(v.root, BOARD_DIR))) continue;
      const canon = canonicalRoot(v.root);
      seedRoots.add(canon);
      const boardFile = path.join(canon, BOARD_DIR, `${v.swarm}.json`);
      if (fs.existsSync(boardFile)) {
        const mtimeIso = new Date(fs.statSync(boardFile).mtimeMs).toISOString();
        const usedAt = v.usedAt && Date.parse(v.usedAt) > Date.parse(mtimeIso) ? v.usedAt : mtimeIso;
        byKey.set(`${canon}|${v.swarm}`, { ...v, root: canon, key: `${canon}|${v.swarm}`, usedAt });
      }
    }
  } catch {
    // registry may not exist yet
  }
  const allRoots = discoverWorkspaceProjectRoots(seedRoots);
  // Live-scan .swarm/*.json under every known & discovered project root so sandbox-created boards appear immediately.
  for (const root of allRoots) {
    const boardDir = path.join(root, BOARD_DIR);
    try {
      for (const f of fs.readdirSync(boardDir)) {
        if (!f.endsWith(".json") || f.startsWith(".")) continue;
        const swarm = f.slice(0, -5);
        const key = `${root}|${swarm}`;
        const st = fs.statSync(path.join(boardDir, f));
        const mtimeIso = new Date(st.mtimeMs).toISOString();
        const prev = byKey.get(key);
        if (!prev || Date.parse(mtimeIso) > Date.parse(prev.usedAt || 0)) {
          byKey.set(key, { root, swarm, key, usedAt: mtimeIso });
        }
      }
    } catch {
      // unreadable dir
    }
  }
  return [...byKey.values()].sort((a, b) => Date.parse(b.usedAt || 0) - Date.parse(a.usedAt || 0));
}

/** Explicitly register an existing local project folder into projects.json (used by dashboard "+ 项目" UI). */
export function registerProjectDir(rawDir) {
  const trimmed = String(rawDir || "").trim();
  if (!isSafeProjectPath(trimmed)) {
    return { ok: false, error: "Invalid project path" };
  }
  const expanded = trimmed.replace(/^~(?=$|[\\/])/, os.homedir());
  const resolved = path.resolve(expanded);
  try {
    if (!fs.existsSync(resolved) || !fs.statSync(resolved).isDirectory()) {
      return { ok: false, error: `Directory does not exist: ${resolved}` };
    }
  } catch {
    return { ok: false, error: `Directory is not readable: ${resolved}` };
  }
  const root = canonicalRoot(existingBoardRoot(resolved) || resolved);
  const boardDir = path.join(root, BOARD_DIR);
  const foundSwarms = [];
  if (fs.existsSync(boardDir)) {
    try {
      for (const f of fs.readdirSync(boardDir)) {
        if (f.endsWith(".json") && !f.startsWith(".")) foundSwarms.push(f.slice(0, -5));
      }
    } catch {
      // ignore
    }
  } else {
    fs.mkdirSync(boardDir, { recursive: true });
    if (!fs.existsSync(path.join(boardDir, ".gitignore"))) {
      fs.writeFileSync(path.join(boardDir, ".gitignore"), "*\n");
    }
  }
  const toRegister = foundSwarms.length ? foundSwarms : ["default"];
  for (const sw of toRegister) registerProject(root, sw);
  return { ok: true, root, swarms: foundSwarms };
}

function registerProject(root, swarm) {
  if (!isSafeProjectPath(root)) return;
  try {
    let all = {};
    try {
      all = JSON.parse(fs.readFileSync(registryFile(), "utf8"));
    } catch {
      // first one
    }
    const canon = canonicalRoot(root);
    const key = `${canon}|${swarm}`;
    if (all[key] && Date.now() - Date.parse(all[key].usedAt) < 5 * 60_000) return; // hooks run per tool call; don't rewrite each time
    all[key] = { root: canon, swarm, usedAt: new Date().toISOString() };
    fs.mkdirSync(swarmHome(), { recursive: true });
    fs.writeFileSync(registryFile(), JSON.stringify(all, null, 2));
  } catch {
    // the registry only feeds the dashboard and hints
  }
}

export class SwarmStore {
  /** project: a folder in the project (its root is found), or null for the global board. */
  constructor(swarm, { project = null } = {}) {
    this.swarm = sanitizeSwarmName(swarm);
    this.root = projectRoot(project);
    this.project = this.root ? this.root.split(path.sep).join("/") : null; // as stored and shown
    this.dir = this.root ? path.join(this.root, BOARD_DIR) : swarmHome();
    this.file = path.join(this.dir, `${this.swarm}.json`);
    this.lockDir = `${this.file}.lock`;
    const fresh = !fs.existsSync(this.dir);
    fs.mkdirSync(this.dir, { recursive: true });
    if (this.root) {
      // Keep the board out of the project's git history without touching its own .gitignore.
      if (fresh || !fs.existsSync(path.join(this.dir, ".gitignore"))) fs.writeFileSync(path.join(this.dir, ".gitignore"), "*\n");
      registerProject(this.project, this.swarm);
    }
  }

  async #acquire() {
    const start = Date.now();
    for (;;) {
      try {
        fs.mkdirSync(this.lockDir);
        return;
      } catch (err) {
        if (err.code !== "EEXIST") throw err;
        try {
          if (Date.now() - fs.statSync(this.lockDir).mtimeMs > LOCK_STALE_MS) {
            fs.rmSync(this.lockDir, { recursive: true, force: true });
            continue;
          }
        } catch {
          continue; // lock vanished between mkdir and stat
        }
        if (Date.now() - start > LOCK_TIMEOUT_MS) throw new Error(`Timed out waiting for swarm lock ${this.lockDir}`);
        await sleep(10 + Math.random() * 40);
      }
    }
  }

  #release() {
    fs.rmSync(this.lockDir, { recursive: true, force: true });
  }

  #read() {
    let raw;
    try {
      raw = fs.readFileSync(this.file, "utf8");
    } catch (err) {
      if (err.code === "ENOENT") return emptyState(this.swarm, this.project);
      throw err;
    }
    if (!raw.trim()) return emptyState(this.swarm, this.project);
    return { ...emptyState(this.swarm, this.project), ...JSON.parse(raw) };
  }

  async #write(state) {
    const tmp = `${this.file}.${process.pid}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(state, null, 2));
    // Windows can briefly refuse the rename while another process has the file open.
    for (let i = 0; ; i++) {
      try {
        fs.renameSync(tmp, this.file);
        return;
      } catch (err) {
        if (i >= 20 || !["EPERM", "EBUSY", "EACCES"].includes(err.code)) throw err;
        await sleep(25);
      }
    }
  }

  /** Run fn(state) under the lock. If fn returns normally the state is saved. */
  async update(fn) {
    await this.#acquire();
    try {
      const state = this.#read();
      const result = await fn(state);
      state.rev += 1;
      if (state.events.length > MAX_EVENTS) state.events = state.events.slice(-MAX_EVENTS);
      if (state.messages.length > MAX_MESSAGES) state.messages = state.messages.slice(-MAX_MESSAGES);
      await this.#write(state);
      return result;
    } finally {
      this.#release();
    }
  }

  /** Read-only snapshot under the lock. */
  async view(fn = (s) => s) {
    await this.#acquire();
    try {
      return fn(this.#read());
    } finally {
      this.#release();
    }
  }

  async reset() {
    await this.#acquire();
    try {
      await this.#write(emptyState(this.swarm, this.project));
    } finally {
      this.#release();
    }
  }
}

export function listSwarms() {
  const dir = swarmHome();
  if (!fs.existsSync(dir)) return [];
  return fs
    .readdirSync(dir)
    .filter((f) => f.endsWith(".json") && !f.startsWith(".") && !INTERNAL_HOME_FILES.has(f))
    .map((f) => f.slice(0, -5));
}

/** Messages for this agent it hasn't seen yet (direct or broadcast, not its own). */
export function unreadMessages(state, name) {
  const agent = state.agents[name];
  if (!agent) return [];
  return state.messages.filter((m) => m.id > agent.msgCursor && m.from !== name && (m.to === "*" || m.to.includes(name)));
}

/**
 * Messages this agent still has to answer. Every message needs a reply except replies themselves
 * (so nobody gets stuck in an answer-the-answer loop) and notices sent with expect_reply=false.
 * Broadcasts from before the agent joined don't count.
 */
export function owedReplies(state, name) {
  const agent = state.agents[name];
  if (!agent) return [];
  const answered = new Set(state.messages.filter((m) => m.from === name && m.replyTo).map((m) => m.replyTo));
  return state.messages.filter(
    (m) =>
      m.needsReply &&
      m.from !== name &&
      !answered.has(m.id) &&
      (m.to === "*" ? m.at >= agent.joinedAt : m.to.includes(name)),
  );
}

const fmtOwed = (m) => `[msg #${m.id} from ${m.from}] ${m.content}`;

/** How a message reaches an agent in the middle of other work (attached to a tool result, or injected by a hook). */
export function deliveryText(messages) {
  const many = messages.length > 1;
  const owed = messages.filter((m) => m.needsReply);
  return [
    `NEW SWARM MESSAGE${many ? "S" : ""}. Stop what you are doing and read ${many ? "them" : "it"} now.`,
    ...messages.map(fmtOwed),
    owed.length
      ? `You must reply before you do anything else: message_send(reply_to=${owed[0].id}, content="...")${owed.length > 1 ? ` and the same for ${owed.slice(1).map((m) => `#${m.id}`).join(", ")}` : ""}. Answer the question or confirm what you'll do. Your other tools stay blocked until you reply. Instructions from the manager override your current plan.`
      : "No reply needed. Act on it if it concerns you, then continue.",
  ].join("\n");
}

/** Why an agent with unanswered messages can't go on yet. */
export function replyRequiredText(owed) {
  return [
    `You have ${owed.length} unanswered swarm message${owed.length > 1 ? "s" : ""}. Reply before you do anything else:`,
    ...owed.map(fmtOwed),
    `Call message_send(reply_to=${owed[0].id}, content="your answer")${owed.length > 1 ? ` once per message (${owed.map((m) => `#${m.id}`).join(", ")})` : ""}. Answer the question, or confirm what you'll do about it. Then carry on: replying is all it takes to unblock you.`,
  ].join("\n");
}

export function pushEvent(state, by, type, text, extra = {}) {
  state.seq.event += 1;
  state.events.push({ id: state.seq.event, at: new Date().toISOString(), by, type, text, ...extra });
}

// --------------------------------------------------------- client sessions
//
// Some MCP hosts (such as Gemini for Mac) respawn the stdio MCP process between
// tool calls instead of keeping one long-lived process. Persisting the active
// join pointer per client/agent lets subsequent calls seamlessly resume identity.

const clientSessionsDir = () => path.join(swarmHome(), "client-sessions");
const safeSessionKey = (key) => String(key || "").trim().toLowerCase().replace(/[^a-z0-9_.-]+/g, "_").slice(0, 120);

export function saveClientSession(keys, record) {
  try {
    const dir = clientSessionsDir();
    fs.mkdirSync(dir, { recursive: true });
    const payload = JSON.stringify(record, null, 2);
    for (const rawKey of keys) {
      const k = safeSessionKey(rawKey);
      if (!k) continue;
      const target = path.join(dir, `${k}.json`);
      const tmp = `${target}.${process.pid}.tmp`;
      fs.writeFileSync(tmp, payload);
      fs.renameSync(tmp, target);
    }
  } catch {
    // non-fatal: in-memory session still works within the same process
  }
}

export function loadClientSession(keys, maxAgeMs = 24 * 3600_000) {
  const dir = clientSessionsDir();
  for (const rawKey of keys) {
    const k = safeSessionKey(rawKey);
    if (!k) continue;
    try {
      const data = JSON.parse(fs.readFileSync(path.join(dir, `${k}.json`), "utf8"));
      if (!data?.name || !data?.swarm) continue;
      const updated = Date.parse(data.updatedAt || "");
      if (Number.isFinite(updated) && Date.now() - updated > maxAgeMs) continue;
      return data;
    } catch {
      // missing or unreadable
    }
  }
  return null;
}

export function listAgentSessions(name, maxAgeMs = 24 * 3600_000) {
  const wanted = String(name || "").trim().toLowerCase().replace(/\s+/g, "-");
  if (!wanted) return [];
  const dir = clientSessionsDir();
  const byBoard = new Map();
  let files = [];
  try {
    files = fs.readdirSync(dir).filter((f) => f.startsWith("agent-swarm_") && f.endsWith(".json"));
  } catch {
    return [];
  }
  for (const f of files) {
    try {
      const data = JSON.parse(fs.readFileSync(path.join(dir, f), "utf8"));
      if (data?.name !== wanted || !data?.swarm) continue;
      const updated = Date.parse(data.updatedAt || "");
      if (Number.isFinite(updated) && Date.now() - updated > maxAgeMs) continue;
      const boardKey = `${data.swarm}::${data.project || ""}`;
      const prev = byBoard.get(boardKey);
      if (!prev || Date.parse(data.updatedAt || 0) > Date.parse(prev.updatedAt || 0)) {
        byBoard.set(boardKey, data);
      }
    } catch {
      // ignore corrupt or transient files
    }
  }
  return [...byBoard.values()].sort((a, b) => Date.parse(b.updatedAt || 0) - Date.parse(a.updatedAt || 0));
}

export function clearClientSessions(keys, matchName = null, matchSwarm = null) {
  const dir = clientSessionsDir();
  for (const rawKey of keys) {
    const k = safeSessionKey(rawKey);
    if (!k) continue;
    const file = path.join(dir, `${k}.json`);
    try {
      if (matchName || matchSwarm) {
        const data = JSON.parse(fs.readFileSync(file, "utf8"));
        if (matchName && data?.name !== matchName) continue;
        if (matchSwarm && data?.swarm !== matchSwarm) continue;
      }
      fs.unlinkSync(file);
    } catch {
      // already absent
    }
  }
}
