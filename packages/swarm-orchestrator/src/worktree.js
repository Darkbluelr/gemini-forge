// Git worktree isolation engine for Swarm tasks.
//
// Gives each parallel worker an isolated git worktree under <repo>/.swarm/worktrees/t<id>
// on branch swarm/<sanitized-swarm>/t<id>, symlinks git-ignored dependency folders
// (.venv, venv, node_modules, */node_modules), checkpoints WIP on handover, and performs
// lock-serialized fail-closed merge-on-done back into the main branch.
//
// SAFETY INVARIANT: Never uses destructive git commands (git reset --hard, git push --force,
// git clean -fd, git branch -D) and never mutates tracked .gitignore files.

import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";

const MERGE_LOCK_STALE_MS = 60_000;
const MERGE_LOCK_TIMEOUT_MS = 20_000;
const GIT_TIMEOUT_MS = 30_000;
const ROOT_DEP_CANDIDATES = [".venv", "venv", "node_modules"];
const TOOL_CACHE_EXCLUDE_CANDIDATES = [".serena/", ".pnpm-store/", ".ckb/", ".tmp/"];

const now = () => new Date().toISOString();
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

let cachedGitEnv = null;
function buildGitEnv() {
  if (cachedGitEnv && cachedGitEnv._rawPath === (process.env.PATH || "")) {
    return cachedGitEnv.env;
  }
  const rawPath = process.env.PATH || "";
  const sep = process.platform === "win32" ? ";" : ":";
  const parts = rawPath.split(sep).filter(Boolean);
  const existing = new Set(parts);
  const home = os.homedir();
  const extraDirs =
    process.platform === "win32"
      ? []
      : [
          path.join(home, ".local", "bin"),
          "/opt/homebrew/bin",
          "/opt/homebrew/sbin",
          "/usr/local/bin",
          path.join(home, ".cargo", "bin"),
        ];
  const prefix = [];
  for (const d of extraDirs) {
    if (!existing.has(d) && fs.existsSync(d)) {
      prefix.push(d);
      existing.add(d);
    }
  }
  const env = prefix.length ? { ...process.env, PATH: [...prefix, ...parts].join(sep) } : process.env;
  cachedGitEnv = { _rawPath: rawPath, env };
  return env;
}

function runGit(dir, args, { timeout = GIT_TIMEOUT_MS } = {}) {
  try {
    const stdout = execFileSync("git", ["-C", dir, ...args], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
      timeout,
      windowsHide: true,
      env: buildGitEnv(),
    });
    return { ok: true, stdout: stdout || "", stderr: "", status: 0 };
  } catch (err) {
    return {
      ok: false,
      stdout: String(err?.stdout || ""),
      stderr: String(err?.stderr || err?.message || ""),
      status: typeof err?.status === "number" ? err.status : 1,
      error: err,
    };
  }
}

function pathExistsLstat(p) {
  try {
    fs.lstatSync(p);
    return true;
  } catch {
    return false;
  }
}

function parseLines(raw) {
  return [...new Set(String(raw || "").split(/\r?\n/).map((s) => s.trim()).filter(Boolean))].sort();
}

function gitCommitIdentityArgs(dir) {
  const args = [];
  const nameRes = runGit(dir, ["config", "--get", "user.name"]);
  if (!nameRes.ok || !nameRes.stdout.trim()) {
    args.push("-c", "user.name=Swarm Worker");
  }
  const emailRes = runGit(dir, ["config", "--get", "user.email"]);
  if (!emailRes.ok || !emailRes.stdout.trim()) {
    args.push("-c", "user.email=swarm@local");
  }
  return args;
}

function resolveGitCommonDir(root) {
  const r = runGit(root, ["rev-parse", "--git-common-dir"]);
  if (!r.ok || !r.stdout.trim()) return null;
  return path.resolve(root, r.stdout.trim());
}

function appendExcludeEntry(excludeFile, entry) {
  const dir = path.dirname(excludeFile);
  fs.mkdirSync(dir, { recursive: true });
  let existing = "";
  try {
    existing = fs.readFileSync(excludeFile, "utf8");
  } catch {
    // create fresh
  }
  const lines = existing.split(/\r?\n/).map((l) => l.trim());
  if (lines.includes(entry)) return false;
  const prefix = existing.length && !existing.endsWith("\n") ? "\n" : "";
  const next = `${existing}${prefix}${entry}\n`;
  const tmp = `${excludeFile}.${process.pid}.${Math.random().toString(16).slice(2, 8)}.tmp`;
  fs.writeFileSync(tmp, next, "utf8");
  fs.renameSync(tmp, excludeFile);
  return true;
}

function checkedOutBranches(root) {
  const map = new Map(); // branchName -> worktreePath
  const res = runGit(root, ["worktree", "list", "--porcelain"]);
  if (!res.ok) return map;
  let curPath = null;
  for (const line of res.stdout.split(/\r?\n/)) {
    if (line.startsWith("worktree ")) {
      curPath = line.slice("worktree ".length).trim();
    } else if (line.startsWith("branch refs/heads/")) {
      const br = line.slice("branch refs/heads/".length).trim();
      if (curPath && br) map.set(br, curPath);
    } else if (!line.trim()) {
      curPath = null;
    }
  }
  return map;
}

const EPHEMERAL_DIRTY_RE = /(?:^|\/)(?:\.swarm|\.serena|\.pnpm-store|\.ckb|\.tmp|__pycache__|\.pytest_cache|\.mypy_cache|\.ruff_cache)(?:\/|$)|\.py[co]$/;

export function isEphemeralDirtyPath(relPath) {
  const norm = String(relPath || "")
    .trim()
    .replace(/\\/g, "/")
    .replace(/^\.\//, "");
  if (!norm) return true;
  if (norm === ".DS_Store" || norm.endsWith("/.DS_Store") || norm === ".devbox/.lock") return true;
  return EPHEMERAL_DIRTY_RE.test(norm);
}

export function normalizeRepoRelPath(relPath, root) {
  let s = String(relPath || "").trim().replace(/\\/g, "/");
  if (!s) return "";
  if (root && path.isAbsolute(s)) {
    const cleanRoot = resolveMainRepoRoot(root) || path.resolve(root);
    const rel = path.relative(cleanRoot, s).replace(/\\/g, "/");
    if (rel && !rel.startsWith("..") && !path.isAbsolute(rel)) s = rel;
  }
  const wtMatch = s.match(/(?:^|\/)\.swarm\/worktrees\/[^/]+\/(.+)$/);
  if (wtMatch) s = wtMatch[1];
  return s.replace(/^\.\//, "").replace(/\/+$/, "");
}

function parsePorcelainPaths(raw) {
  const files = new Set();
  for (const line of String(raw || "").split(/\r?\n/)) {
    if (!line || line.length < 4) continue;
    const payload = line.slice(3);
    if (!payload) continue;
    const parts = payload.includes(" -> ") ? payload.split(" -> ") : [payload];
    for (const part of parts) {
      const clean = part.trim().replace(/^"|"$/g, "").replace(/\\/g, "/");
      if (clean) files.add(clean);
    }
  }
  return files;
}

export function pathsOverlap(a, b) {
  return a === b || a.startsWith(`${b}/`) || b.startsWith(`${a}/`);
}

async function acquireMergeLock(root) {
  const swarmDir = path.join(root, ".swarm");
  fs.mkdirSync(swarmDir, { recursive: true });
  const lockDir = path.join(swarmDir, ".merge.lock");
  const start = Date.now();
  for (;;) {
    try {
      fs.mkdirSync(lockDir);
      return lockDir;
    } catch (err) {
      if (err.code !== "EEXIST") throw err;
      try {
        if (Date.now() - fs.statSync(lockDir).mtimeMs > MERGE_LOCK_STALE_MS) {
          fs.rmSync(lockDir, { recursive: true, force: true });
          continue;
        }
      } catch {
        continue;
      }
      if (Date.now() - start > MERGE_LOCK_TIMEOUT_MS) {
        return null;
      }
      await sleep(20 + Math.random() * 50);
    }
  }
}

function releaseMergeLock(lockDir) {
  if (!lockDir) return;
  try {
    fs.rmSync(lockDir, { recursive: true, force: true });
  } catch {
    // already released
  }
}

/**
 * If p is inside <repo>/.swarm/worktrees/<seg>(/...), strips /.swarm/worktrees/... and returns <repo>.
 */
export function resolveMainRepoRoot(p) {
  if (!p) return null;
  const resolved = path.resolve(String(p));
  const m = resolved.match(/[\\/]\.swarm[\\/]worktrees(?:[\\/].*)?$/);
  if (m && m.index > 0) {
    return resolved.slice(0, m.index);
  }
  return resolved;
}

export function listMainDirtyFiles(project) {
  const root = resolveMainRepoRoot(project);
  if (!root || !isGitRepoWithHead(root).ok) return [];
  const res = runGit(root, ["-c", "core.quotepath=false", "status", "--porcelain", "-uall"]);
  if (!res.ok) return [];
  return [...parsePorcelainPaths(res.stdout)].filter((f) => !isEphemeralDirtyPath(f)).sort();
}

export function collectTransitiveDepIds(tasks, task) {
  const byId = new Map((tasks || []).map((t) => [t.id, t]));
  const visited = new Set();
  const queue = [...(task?.dependsOn || [])];
  while (queue.length > 0) {
    const id = queue.shift();
    if (id == null || visited.has(id)) continue;
    visited.add(id);
    const up = byId.get(id);
    if (up && Array.isArray(up.dependsOn)) {
      for (const nextId of up.dependsOn) {
        if (!visited.has(nextId)) queue.push(nextId);
      }
    }
  }
  return [...visited].sort((a, b) => a - b);
}

// Positive Merkle-DAG ancestry memoization: for fixed (root, commitSha, headSha),
// if commitSha is an ancestor of headSha, that relationship is immutable in Git.
const POSITIVE_ANCESTOR_CACHE = new Set();
const MAX_POSITIVE_ANCESTOR_CACHE = 4096;

function isCommitAncestorOfHead(root, mergeCommit, headSha, localCache = null) {
  const key = `${root}|${mergeCommit}|${headSha || ""}`;
  if (headSha && POSITIVE_ANCESTOR_CACHE.has(key)) return true;
  if (localCache && localCache.has(mergeCommit)) return localCache.get(mergeCommit);
  const ancRes = runGit(root, ["merge-base", "--is-ancestor", mergeCommit, "HEAD"]);
  const ok = Boolean(ancRes.ok);
  if (localCache) localCache.set(mergeCommit, ok);
  if (ok && headSha) {
    if (POSITIVE_ANCESTOR_CACHE.size >= MAX_POSITIVE_ANCESTOR_CACHE) {
      POSITIVE_ANCESTOR_CACHE.clear();
    }
    POSITIVE_ANCESTOR_CACHE.add(key);
  }
  return ok;
}

/**
 * Fail-closed gate verifying all transitive `done` upstream dependencies of `task`
 * have safely landed in main git HEAD (no unmerged worktrees, non-ancestor mergeCommits,
 * or uncommitted upstream shared edits left in the main working tree).
 */
export function verifyUpstreamLanded(project, state, task, opts = {}) {
  const root = resolveMainRepoRoot(project || state?.project);
  const gitInfo = opts.gitInfo || isGitRepoWithHead(root);
  if (!gitInfo.ok) {
    return { ok: true, skipped: true, code: null, blockers: [], detail: "" };
  }
  const ancestorIds = collectTransitiveDepIds(state?.tasks || [], task);
  if (ancestorIds.length === 0) {
    return { ok: true, skipped: false, code: null, blockers: [], detail: "" };
  }

  let dirtyCache = Array.isArray(opts.dirtyMain) ? opts.dirtyMain : null;
  const getDirtyMain = () => {
    if (dirtyCache === null) dirtyCache = listMainDirtyFiles(root);
    return dirtyCache;
  };

  const byId = new Map((state?.tasks || []).map((t) => [t.id, t]));
  const blockers = [];

  for (const depId of ancestorIds) {
    const up = byId.get(depId);
    if (!up || up.status !== "done") continue;

    const wt = up.worktree || null;
    const mergeCommit = up.mergeCommit || wt?.mergeCommit || null;

    if (wt && wt.status !== "merged" && wt.status !== "cancelled") {
      blockers.push({
        depId: up.id,
        title: up.title || "",
        code: "UPSTREAM_WORKTREE_UNMERGED",
        branch: wt.branch || null,
        path: wt.path || null,
        status: wt.status || "active",
        detail: `前置任务 #${up.id}（「${up.title || ""}」）处于 worktree (${wt.branch || wt.path || wt.status || "active"}) 未合入 main（status=${wt.status || "active"}），禁止基于陈旧 HEAD 切分下游 worktree。请先在原 worktree 收尾并执行 swarmctl done --task ${up.id} 合入 main。`,
      });
      continue;
    }

    if (mergeCommit && !wt?.noChanges) {
      const isAnc = isCommitAncestorOfHead(root, mergeCommit, gitInfo.head, opts.ancestorCache || null);
      if (!isAnc) {
        blockers.push({
          depId: up.id,
          title: up.title || "",
          code: "UPSTREAM_COMMIT_NOT_IN_HEAD",
          mergeCommit,
          head: gitInfo.head,
          detail: `前置任务 #${up.id}（「${up.title || ""}」）的合入提交 ${mergeCommit.slice(0, 8)} 不在当前 main HEAD (${gitInfo.head.slice(0, 8)}) 祖先链上，请先合并至当前分支后再继续。`,
        });
      }
      continue;
    }

    if (!mergeCommit && !wt?.noChanges) {
      const dirty = getDirtyMain();
      if (dirty.length === 0) continue;
      const upLocks = Object.entries(state?.locks || {})
        .filter(([, l]) => l?.taskId === up.id)
        .map(([p]) => p);
      const upFiles = [
        ...new Set([
          ...(Array.isArray(up.files) ? up.files : []),
          ...(Array.isArray(up.uncommittedFiles) ? up.uncommittedFiles : []),
          ...upLocks,
        ]),
      ]
        .map((f) => normalizeRepoRelPath(f, root))
        .filter((f) => f && !isEphemeralDirtyPath(f));

      const dirtyGovernance =
        up.landedInHead === true ? [] : dirty.filter((f) => f === ".devbox" || f.startsWith(".devbox/"));
      let overlapDirty = dirty.filter((mf) => upFiles.some((uf) => pathsOverlap(mf, uf)));
      if (dirtyGovernance.length > 0) {
        overlapDirty = [...new Set([...overlapDirty, ...dirtyGovernance])].sort();
      }
      if (up.landedInHead === false && upFiles.length === 0 && overlapDirty.length === 0) {
        overlapDirty = dirty;
      }

      if (overlapDirty.length > 0) {
        blockers.push({
          depId: up.id,
          title: up.title || "",
          code: "UPSTREAM_UNCOMMITTED_IN_MAIN",
          files: overlapDirty,
          detail: `前置任务 #${up.id}（「${up.title || ""}」）未将改动提交至 main HEAD，主工作区仍滞留未提交文件: ${overlapDirty.join(", ")}。请先在主仓核验并 git commit 后再切分下游 worktree。`,
        });
      }
    }
  }

  return {
    ok: blockers.length === 0,
    skipped: false,
    code: blockers.length ? "UPSTREAM_NOT_IN_HEAD" : null,
    blockers,
    head: gitInfo.head,
    branch: gitInfo.branch,
    detail: blockers.map((b) => b.detail).join(" | "),
  };
}

/**
 * Guard against switching a board from `shared` -> `worktree` while shared tasks are in_progress
 * or uncommitted non-ephemeral edits remain in main repo working tree.
 */
export function checkWorktreeSwitchSafety(project, state, { force = false } = {}) {
  if (force) {
    return { ok: true, skipped: false, code: null, dirtyFiles: [], activeSharedTaskIds: [], detail: "" };
  }
  const root = resolveMainRepoRoot(project || state?.project);
  const gitInfo = isGitRepoWithHead(root);
  if (!gitInfo.ok) {
    return { ok: true, skipped: true, code: null, dirtyFiles: [], activeSharedTaskIds: [], detail: "" };
  }
  const activeSharedTaskIds = (state?.tasks || [])
    .filter((t) => t.status === "in_progress" && (!t.worktree || t.worktree.status === "merged" || t.worktree.status === "cancelled"))
    .map((t) => t.id);
  const dirtyFiles = listMainDirtyFiles(root);
  if (activeSharedTaskIds.length > 0) {
    const ids = activeSharedTaskIds.map((id) => `#${id}`).join(", ");
    return {
      ok: false,
      skipped: false,
      code: "ACTIVE_SHARED_TASKS",
      dirtyFiles,
      activeSharedTaskIds,
      detail: `仍有共享模式（shared）进行中任务 ${ids}，暂禁止切换为 worktree 模式；请先让它们收尾并提交主仓改动（或显式传 --force）。`,
    };
  }
  if (dirtyFiles.length > 0) {
    const preview = dirtyFiles.slice(0, 10).join(", ") + (dirtyFiles.length > 10 ? ` 等共 ${dirtyFiles.length} 个文件` : "");
    return {
      ok: false,
      skipped: false,
      code: "MAIN_TREE_DIRTY",
      dirtyFiles,
      activeSharedTaskIds: [],
      detail: `主工作区仍有未提交改动（${preview}），禁止在未合入提交前切换至 worktree 模式（否则后续 worktree 将从缺少这些改动的旧 HEAD 切出）。请先在主仓 git add & git commit 提交（或清理工作区）后再切换（或显式传 --force / force:true）。`,
    };
  }
  return { ok: true, skipped: false, code: null, dirtyFiles: [], activeSharedTaskIds: [], detail: "" };
}

/**
 * Verify that project is a valid git working tree with at least one commit (valid HEAD).
 * Returns { ok: boolean, head: string | null, branch: string | null, reason?: string }.
 */
export function isGitRepoWithHead(project) {
  const root = resolveMainRepoRoot(project);
  if (!root || !fs.existsSync(root)) {
    return { ok: false, head: null, branch: null, reason: "missing_project_dir" };
  }
  const inside = runGit(root, ["rev-parse", "--is-inside-work-tree"]);
  if (!inside.ok || inside.stdout.trim() !== "true") {
    return { ok: false, head: null, branch: null, reason: "not_git_repo" };
  }
  const headRes = runGit(root, ["rev-parse", "--verify", "HEAD"]);
  if (!headRes.ok || !headRes.stdout.trim()) {
    return { ok: false, head: null, branch: null, reason: "no_head_commit" };
  }
  const branchRes = runGit(root, ["symbolic-ref", "--short", "-q", "HEAD"]);
  const branch = branchRes.ok && branchRes.stdout.trim() ? branchRes.stdout.trim() : null;
  return { ok: true, head: headRes.stdout.trim(), branch };
}

/**
 * Convert an arbitrary swarm name (including Chinese, spaces, or git-unsafe punctuation)
 * into a safe, collision-resistant git branch ref segment that always passes git check-ref-format.
 */
export function sanitizeRefSegment(raw) {
  const input = String(raw ?? "default").trim() || "default";
  const hash = crypto.createHash("sha1").update(input, "utf8").digest("hex").slice(0, 8);
  const hasNonAscii = /[^\x00-\x7F]/.test(input);
  const slug = input
    .toLowerCase()
    .replace(/[^a-z0-9_-]+/g, "-")
    .replace(/-+/g, "-")
    .replace(/^[-_]+|[-_]+$/g, "")
    .slice(0, 32)
    .replace(/[-_]+$/g, "");

  if (!slug) return `s-${hash}`;
  if (hasNonAscii) return `${slug}-${hash}`;
  return slug;
}

/**
 * Compute worktree directory path for a task: <project>/.swarm/worktrees/t<taskId> (forward slashes).
 */
export function taskWorktreeDir(project, taskId) {
  const root = resolveMainRepoRoot(project) || path.resolve(String(project));
  return path.join(root, ".swarm", "worktrees", `t${taskId}`).replace(/\\/g, "/");
}

/**
 * Compute git branch name for a task: swarm/<sanitized-swarm>/t<taskId>.
 */
export function taskBranchName(swarm, taskId) {
  return `swarm/${sanitizeRefSegment(swarm)}/t${taskId}`;
}

/**
 * Idempotently ensure .swarm/worktrees/ is listed in <gitCommonDir>/info/exclude
 * and <project>/.swarm/.gitignore contains `*`. Never mutates tracked .gitignore.
 */
export function ensureWorktreeExcluded(project) {
  const root = resolveMainRepoRoot(project);
  if (!root) return { ok: false, reason: "missing_project_dir" };
  const commonDir = resolveGitCommonDir(root);
  if (!commonDir) return { ok: false, reason: "not_git_repo" };
  const excludeFile = path.join(commonDir, "info", "exclude");
  appendExcludeEntry(excludeFile, ".swarm/worktrees/");
  // Auto-exclude untracked local tool-cache directories (never touching tracked paths) so parallel worktrees
  // never collide on `.serena/project.yml` or trip repo hygiene hooks.
  for (const dirEntry of TOOL_CACHE_EXCLUDE_CANDIDATES) {
    const bare = dirEntry.replace(/\/+$/, "");
    const tracked = runGit(root, ["ls-files", "--", bare]);
    if (tracked.ok && tracked.stdout.trim() === "") {
      appendExcludeEntry(excludeFile, dirEntry);
    }
  }

  const swarmDir = path.join(root, ".swarm");
  fs.mkdirSync(swarmDir, { recursive: true });
  const swarmGitignore = path.join(swarmDir, ".gitignore");
  if (!fs.existsSync(swarmGitignore)) {
    fs.writeFileSync(swarmGitignore, "*\n", "utf8");
  }
  return { ok: true, excludeFile };
}

/**
 * Reuse git-ignored dependency directories (.venv, venv, node_modules, and 1-level subdirs node_modules)
 * via symlinks so worktrees avoid redundant installs without polluting git status or commits.
 */
function linkIgnoredDeps(project, wtDir) {
  const root = resolveMainRepoRoot(project);
  const commonDir = resolveGitCommonDir(root);
  const excludeFile = commonDir ? path.join(commonDir, "info", "exclude") : null;
  const candidates = [...ROOT_DEP_CANDIDATES];

  try {
    for (const ent of fs.readdirSync(root, { withFileTypes: true })) {
      if (ent.name.startsWith(".") || ent.name === "node_modules" || ent.name === "venv") continue;
      if (!ent.isDirectory()) continue;
      const subNodeModules = path.join(root, ent.name, "node_modules");
      const wtSubDir = path.join(wtDir, ent.name);
      if (fs.existsSync(subNodeModules) && fs.existsSync(wtSubDir)) {
        try {
          if (fs.statSync(wtSubDir).isDirectory()) {
            candidates.push(`${ent.name}/node_modules`);
          }
        } catch {
          // ignore unreadable subdir
        }
      }
    }
  } catch {
    // ignore unreadable root
  }

  const linked = [];
  const symType = process.platform === "win32" ? "junction" : "dir";
  for (const rel of candidates) {
    const src = path.join(root, rel);
    const dst = path.join(wtDir, rel);
    if (!fs.existsSync(src)) continue;
    if (pathExistsLstat(dst)) continue;

    // Require BOTH git check-ignore exit 0 AND zero tracked files under rel.
    if (!runGit(root, ["check-ignore", "-q", "--", rel]).ok) continue;
    const tracked = runGit(root, ["ls-files", "--", rel]);
    if (!tracked.ok || tracked.stdout.trim() !== "") continue;

    try {
      fs.symlinkSync(src, dst, symType);
    } catch {
      continue;
    }

    // Trailing-slash .gitignore patterns like "node_modules/" match directories, not symlinks.
    // Verify git status inside wtDir ignores the symlink; if not, add anchored /<rel> to
    // .git/info/exclude (never tracked .gitignore) and re-check; unlink if still untracked.
    const st1 = runGit(wtDir, ["-c", "core.quotepath=false", "status", "--porcelain", "--", rel]);
    if (st1.ok && st1.stdout.trim() !== "") {
      if (excludeFile) {
        appendExcludeEntry(excludeFile, `/${rel.replace(/\\/g, "/")}`);
      }
      const st2 = runGit(wtDir, ["-c", "core.quotepath=false", "status", "--porcelain", "--", rel]);
      if (!st2.ok || st2.stdout.trim() !== "") {
        try {
          fs.unlinkSync(dst);
        } catch {
          // best effort
        }
        continue;
      }
    }
    linked.push(rel);
  }
  return linked;
}

function reuseMountedWorktree({ root, wtDir, branch, gitInfo, existingWorktree = null }) {
  const symBranch = runGit(wtDir, ["symbolic-ref", "--short", "-q", "HEAD"]).stdout.trim();
  const activeBranch = symBranch || branch;
  const wtHeadRes = runGit(wtDir, ["rev-parse", "--verify", "HEAD"]);
  const wtHead = wtHeadRes.ok ? wtHeadRes.stdout.trim() : "";
  let nextBaseCommit = existingWorktree?.baseCommit || gitInfo.head;
  let fastForwardedFrom = null;

  if (wtHead && wtHead !== gitInfo.head) {
    const aheadRes = runGit(root, ["rev-list", "--count", `HEAD..${wtHead}`]);
    const commitsAhead = aheadRes.ok ? Number(aheadRes.stdout.trim()) || 0 : 0;
    if (commitsAhead === 0) {
      const ffRes = runGit(wtDir, ["merge", "--ff-only", gitInfo.head]);
      if (!ffRes.ok) {
        return {
          ok: false,
          skipped: false,
          reason: "worktree_stale_ff_failed",
          detail: `Reused worktree ${wtDir} (${activeBranch}) is behind main HEAD (${gitInfo.head.slice(0, 8)}) with 0 commits ahead, but fast-forward failed (uncommitted worktree edits may overlap new main commits): ${(ffRes.stderr || ffRes.stdout || "").trim()}`,
          worktree: existingWorktree || null,
        };
      }
      fastForwardedFrom = wtHead;
      nextBaseCommit = gitInfo.head;
    }
  } else if (wtHead && wtHead === gitInfo.head) {
    nextBaseCommit = gitInfo.head;
  }

  linkIgnoredDeps(root, wtDir);
  return {
    ok: true,
    skipped: false,
    reused: true,
    ...(fastForwardedFrom ? { fastForwardedFrom } : {}),
    worktree: {
      ...(existingWorktree || {}),
      path: wtDir,
      branch: activeBranch,
      baseBranch: existingWorktree?.baseBranch || gitInfo.branch,
      baseCommit: nextBaseCommit,
      createdAt: existingWorktree?.createdAt || now(),
      status: "active",
    },
  };
}

/**
 * Prepare (or reuse) an isolated git worktree for a claimed task.
 * Gracefully skips (ok: true, skipped: true) on non-git dirs or repos with no commits yet.
 */
export function prepareTaskWorktree({ project, swarm, taskId, existingWorktree = null }) {
  const root = resolveMainRepoRoot(project);
  const gitInfo = isGitRepoWithHead(root);
  if (!gitInfo.ok) {
    return { ok: true, skipped: true, reason: "not_git_repo_or_no_head", worktree: null };
  }

  ensureWorktreeExcluded(root);

  let branch = existingWorktree?.branch || taskBranchName(swarm, taskId);
  let wtDir = existingWorktree?.path ? existingWorktree.path.replace(/\\/g, "/") : taskWorktreeDir(root, taskId);

  // Reuse if already mounted with a valid .git pointer for this branch.
  if (fs.existsSync(wtDir) && fs.existsSync(path.join(wtDir, ".git"))) {
    const curBranch = runGit(wtDir, ["symbolic-ref", "--short", "-q", "HEAD"]).stdout.trim();
    if (!curBranch || curBranch === branch) {
      return reuseMountedWorktree({ root, wtDir, branch, gitInfo, existingWorktree });
    }
    // Another swarm is actively using .swarm/worktrees/t<id>; pick a non-colliding sibling dir.
    wtDir = path.join(root, ".swarm", "worktrees", `${sanitizeRefSegment(swarm)}-t${taskId}`).replace(/\\/g, "/");
    if (fs.existsSync(wtDir) && fs.existsSync(path.join(wtDir, ".git"))) {
      return reuseMountedWorktree({ root, wtDir, branch, gitInfo, existingWorktree });
    }
  }

  // Prune stale worktree metadata before creating or remounting.
  runGit(root, ["worktree", "prune"]);
  fs.mkdirSync(path.dirname(wtDir), { recursive: true });

  // If wtDir exists without .git, remove only if empty; otherwise pick a fresh sibling dir.
  if (fs.existsSync(wtDir) && !fs.existsSync(path.join(wtDir, ".git"))) {
    try {
      const entries = fs.readdirSync(wtDir);
      if (entries.length === 0) {
        fs.rmdirSync(wtDir);
      } else {
        for (let n = 2; n < 100; n++) {
          const cand = `${wtDir}-r${n}`;
          if (!fs.existsSync(cand)) {
            wtDir = cand;
            break;
          }
        }
      }
    } catch {
      // let git worktree add report if unusable
    }
  }

  const checkedOut = checkedOutBranches(root);
  const branchExists = runGit(root, ["show-ref", "--verify", "--quiet", `refs/heads/${branch}`]).ok;

  const pickFreshBranch = (base) => {
    for (let n = 2; n < 100; n++) {
      const cand = `${base}-r${n}`;
      if (!runGit(root, ["show-ref", "--verify", "--quiet", `refs/heads/${cand}`]).ok && !checkedOut.has(cand)) {
        return cand;
      }
    }
    return `${base}-${Date.now().toString(36)}`;
  };

  let addRes;
  if (branchExists) {
    const aheadRes = runGit(root, ["rev-list", "--count", `HEAD..${branch}`]);
    const commitsAhead = aheadRes.ok ? Number(aheadRes.stdout.trim()) || 0 : 0;
    const mountedAt = checkedOut.get(branch);

    if (commitsAhead > 0) {
      if (mountedAt && fs.existsSync(mountedAt) && fs.existsSync(path.join(mountedAt, ".git"))) {
        return reuseMountedWorktree({
          root,
          wtDir: mountedAt.replace(/\\/g, "/"),
          branch,
          gitInfo,
          existingWorktree,
        });
      }
      // Branch has WIP/handover commits ahead of HEAD: remount it so partial work survives!
      addRes = runGit(root, ["worktree", "add", wtDir, branch]);
    } else if (!mountedAt) {
      // Stale branch at/behind HEAD and not checked out elsewhere: move cleanly to current HEAD.
      const moveRes = runGit(root, ["branch", "-f", branch, "HEAD"]);
      if (moveRes.ok) {
        addRes = runGit(root, ["worktree", "add", wtDir, branch]);
      } else {
        branch = pickFreshBranch(branch);
        addRes = runGit(root, ["worktree", "add", "-b", branch, wtDir, "HEAD"]);
      }
    } else {
      // Checked out elsewhere: pick a fresh -r2 suffix branch on current HEAD.
      branch = pickFreshBranch(branch);
      addRes = runGit(root, ["worktree", "add", "-b", branch, wtDir, "HEAD"]);
    }
  } else {
    addRes = runGit(root, ["worktree", "add", "-b", branch, wtDir, "HEAD"]);
  }

  if (!addRes.ok) {
    return {
      ok: false,
      skipped: false,
      reason: "worktree_add_failed",
      detail: (addRes.stderr || addRes.stdout || "git worktree add failed").trim(),
      worktree: null,
    };
  }

  linkIgnoredDeps(root, wtDir);

  return {
    ok: true,
    skipped: false,
    reused: false,
    worktree: {
      path: wtDir,
      branch,
      baseBranch: gitInfo.branch,
      baseCommit: gitInfo.head,
      createdAt: now(),
      status: "active",
    },
  };
}

/**
 * Checkpoint any uncommitted changes inside a task worktree onto its branch during handover (--status todo).
 * Keeps worktree and branch alive with status "handover".
 */
export function checkpointHandoverWorktree({ project, swarm, taskId, agent, summary = "", worktree }) {
  const wtDir = worktree?.path;
  if (!wtDir || !fs.existsSync(wtDir)) {
    return {
      ok: true,
      committed: false,
      commitSha: null,
      worktree: worktree ? { ...worktree, status: "handover", handoverAt: now() } : null,
    };
  }

  // Never commit unresolved conflict markers during handover.
  const unmerged = parseLines(runGit(wtDir, ["-c", "core.quotepath=false", "diff", "--name-only", "--diff-filter=U"]).stdout);
  if (unmerged.length > 0) {
    return {
      ok: false,
      committed: false,
      commitSha: null,
      detail: `Unresolved conflicts in worktree during handover: ${unmerged.join(", ")}`,
      worktree: { ...worktree, status: "conflict" },
    };
  }

  const st = runGit(wtDir, ["status", "--porcelain"]);
  if (st.ok && st.stdout.trim() !== "") {
    const addRes = runGit(wtDir, ["add", "-A"]);
    if (!addRes.ok) {
      return {
        ok: false,
        committed: false,
        commitSha: null,
        detail: (addRes.stderr || addRes.stdout || "git add failed").trim(),
        worktree,
      };
    }
    const stagedDiff = runGit(wtDir, ["diff", "--cached", "--quiet"]);
    if (!stagedDiff.ok) {
      const msg = `swarm(${swarm}): [WIP handover] task #${taskId} (${agent || "worker"})`;
      // WIP handover checkpoints preserve unfinished work mid-task; bypass pre-commit hooks so incomplete edits
      // are never rejected before a clean window takes over (final merge commits still run all hooks normally).
      const commitArgs = [...gitCommitIdentityArgs(wtDir), "commit", "--no-verify", "-m", msg];
      if (summary && String(summary).trim()) {
        commitArgs.push("-m", String(summary).trim().slice(0, 500));
      }
      const commitRes = runGit(wtDir, commitArgs);
      if (!commitRes.ok) {
        return {
          ok: false,
          committed: false,
          commitSha: null,
          detail: (commitRes.stderr || commitRes.stdout || "git commit failed").trim(),
          worktree,
        };
      }
      const sha = runGit(wtDir, ["rev-parse", "HEAD"]).stdout.trim() || null;
      return {
        ok: true,
        committed: true,
        commitSha: sha,
        worktree: {
          ...worktree,
          status: "handover",
          lastHandoverCommit: sha,
          handoverAt: now(),
        },
      };
    }
  }

  const headSha = runGit(wtDir, ["rev-parse", "HEAD"]).stdout.trim() || null;
  return {
    ok: true,
    committed: false,
    commitSha: headSha,
    worktree: {
      ...worktree,
      status: "handover",
      handoverAt: now(),
    },
  };
}

/**
 * Remove a task worktree directory and optionally safe-delete its branch (`git branch -d`, never `-D`).
 */
export function cleanupTaskWorktree({ project, worktree, deleteBranch = false }) {
  const root = resolveMainRepoRoot(project);
  let removedWorktree = false;
  let deletedBranch = false;
  const details = [];

  if (!root || !fs.existsSync(root)) {
    return { ok: false, removedWorktree: false, deletedBranch: false, detail: "Project directory missing" };
  }

  const wtDir = worktree?.path;
  if (wtDir && fs.existsSync(wtDir)) {
    const rmRes = runGit(root, ["worktree", "remove", "--force", wtDir]);
    if (rmRes.ok) {
      removedWorktree = true;
    } else {
      details.push((rmRes.stderr || rmRes.stdout || "git worktree remove failed").trim());
      runGit(root, ["worktree", "prune"]);
    }
  } else if (wtDir) {
    runGit(root, ["worktree", "prune"]);
  }

  if (deleteBranch && worktree?.branch) {
    const exists = runGit(root, ["show-ref", "--verify", "--quiet", `refs/heads/${worktree.branch}`]).ok;
    if (exists) {
      // Lowercase -d ONLY: refuses to delete if commits are unmerged.
      const brRes = runGit(root, ["branch", "-d", worktree.branch]);
      if (brRes.ok) {
        deletedBranch = true;
      } else {
        details.push((brRes.stderr || brRes.stdout || "git branch -d failed").trim());
      }
    }
  }

  return {
    ok: true,
    removedWorktree,
    deletedBranch,
    detail: details.join("; "),
  };
}

/**
 * Serialized fail-closed merge-on-done:
 * 1. Acquires per-project .swarm/.merge.lock (always released in finally).
 * 2. Auto-commits uncommitted edits inside the task worktree.
 * 3. Guards against dirty-main overlapping files before touching main.
 * 4. Runs `git merge --no-ff` into main; on success removes worktree + safe-deletes branch.
 * 5. On conflict immediately aborts merge (`git merge --abort`), preserving worktree & branch.
 */
export async function mergeAndCleanupTaskWorktree({
  project,
  swarm,
  taskId,
  agent,
  title = "",
  worktree,
  lockedFiles = [],
  otherLockedFiles = [],
  taskClaimedAt = null,
  hasActiveSharedPeer = false,
  taskFiles = [],
  allowMainDirtyNoop = false,
}) {
  const root = resolveMainRepoRoot(project);
  if (!root || !fs.existsSync(root)) {
    return {
      ok: false,
      code: "WORKTREE_MISSING",
      merged: false,
      mergeCommit: null,
      files: [],
      conflicts: [],
      detail: `Main project directory not found: ${project}`,
      worktree,
    };
  }

  const lockDir = await acquireMergeLock(root);
  if (!lockDir) {
    return {
      ok: false,
      code: "MERGE_LOCK_TIMEOUT",
      merged: false,
      mergeCommit: null,
      files: [],
      conflicts: [],
      detail: `Timed out waiting for merge lock in ${path.join(root, ".swarm", ".merge.lock")}`,
      worktree,
    };
  }

  try {
    const headInfo = isGitRepoWithHead(root);
    if (!headInfo.ok) {
      return {
        ok: false,
        code: "NOT_GIT_REPO",
        merged: false,
        mergeCommit: null,
        files: [],
        conflicts: [],
        detail: `Main project is not a valid git repository with HEAD (${headInfo.reason})`,
        worktree,
      };
    }
    const currentHead = headInfo.head;
    const targetBase = headInfo.branch || worktree?.baseBranch || "HEAD";
    const wtDir = worktree?.path;

    // 1. Missing worktree directory check
    if (!wtDir || !fs.existsSync(wtDir)) {
      const br = worktree?.branch;
      if (br && runGit(root, ["show-ref", "--verify", "--quiet", `refs/heads/${br}`]).ok) {
        const isMerged = runGit(root, ["merge-base", "--is-ancestor", br, "HEAD"]).ok;
        if (isMerged) {
          cleanupTaskWorktree({ project: root, worktree, deleteBranch: true });
          return {
            ok: true,
            code: "ALREADY_MERGED",
            merged: true,
            mergeCommit: currentHead,
            files: Array.isArray(worktree?.files) ? worktree.files : [],
            conflicts: [],
            detail: `Branch ${br} was already merged into HEAD`,
            worktree: { ...worktree, status: "merged", mergeCommit: currentHead, mergedAt: now() },
          };
        }
      } else if (worktree?.status === "merged") {
        return {
          ok: true,
          code: "ALREADY_MERGED",
          merged: true,
          mergeCommit: worktree.mergeCommit || currentHead,
          files: Array.isArray(worktree.files) ? worktree.files : [],
          conflicts: [],
          detail: "Worktree was already merged",
          worktree,
        };
      }
      return {
        ok: false,
        code: "WORKTREE_MISSING",
        merged: false,
        mergeCommit: null,
        files: [],
        conflicts: [],
        detail: `Task #${taskId} worktree directory is missing (${wtDir || "unset"}) and its branch is not merged into HEAD.`,
        worktree,
      };
    }

    // 1b. Guard against unresolved conflict markers left inside the task worktree itself
    const wtUnmerged = parseLines(
      runGit(wtDir, ["-c", "core.quotepath=false", "diff", "--name-only", "--diff-filter=U"]).stdout,
    );
    if (wtUnmerged.length > 0) {
      return {
        ok: false,
        code: "WORKTREE_UNRESOLVED_CONFLICTS",
        merged: false,
        mergeCommit: null,
        files: [],
        conflicts: wtUnmerged,
        baseBranch: targetBase,
        detail: `Worktree ${wtDir} still has unresolved merge conflicts in: ${wtUnmerged.join(", ")}. Resolve them, re-run tests, commit inside ${wtDir}, then re-run swarmctl done.`,
        worktree: { ...worktree, status: "conflict", lastConflicts: wtUnmerged },
      };
    }

    // 2. Auto-commit any uncommitted changes inside worktree.path
    const wtStatus = runGit(wtDir, ["status", "--porcelain"]);
    if (wtStatus.ok && wtStatus.stdout.trim() !== "") {
      const addRes = runGit(wtDir, ["add", "-A"]);
      if (!addRes.ok) {
        return {
          ok: false,
          code: "WORKTREE_COMMIT_FAILED",
          merged: false,
          mergeCommit: null,
          files: [],
          conflicts: [],
          detail: `Failed to stage worktree changes: ${(addRes.stderr || addRes.stdout).trim()}`,
          worktree,
        };
      }
      const stagedDiff = runGit(wtDir, ["diff", "--cached", "--quiet"]);
      if (!stagedDiff.ok) {
        const commitMsg = `swarm(${swarm}): task #${taskId}${title ? ` ${title}` : ""}`;
        const commitRes = runGit(wtDir, [...gitCommitIdentityArgs(wtDir), "commit", "-m", commitMsg]);
        if (!commitRes.ok) {
          return {
            ok: false,
            code: "WORKTREE_COMMIT_FAILED",
            merged: false,
            mergeCommit: null,
            files: [],
            conflicts: [],
            detail: `Failed to auto-commit worktree changes: ${(commitRes.stderr || commitRes.stdout).trim()}`,
            worktree,
          };
        }
      }
    }

    // 3. Determine branch, commits ahead, and changed files
    const branch = worktree.branch || runGit(wtDir, ["symbolic-ref", "--short", "-q", "HEAD"]).stdout.trim();
    if (!branch) {
      return {
        ok: false,
        code: "WORKTREE_DETACHED",
        merged: false,
        mergeCommit: null,
        files: [],
        conflicts: [],
        detail: `Worktree ${wtDir} has no branch reference.`,
        worktree,
      };
    }

    const aheadRes = runGit(root, ["rev-list", "--count", `HEAD..${branch}`]);
    const commitsAhead = aheadRes.ok ? Number(aheadRes.stdout.trim()) || 0 : 0;
    if (commitsAhead === 0) {
      if (!allowMainDirtyNoop) {
        const dirtyMain = listMainDirtyFiles(root);
        if (dirtyMain.length > 0) {
          const ownPaths = [...new Set([...(lockedFiles || []), ...(taskFiles || [])])]
            .map((p) => normalizeRepoRelPath(p, root))
            .filter((p) => p && !isEphemeralDirtyPath(p));
          const lockedOverlap = dirtyMain.filter((mf) => ownPaths.some((lf) => pathsOverlap(mf, lf)));
          const recentMainDirty = [];
          const claimedMs = taskClaimedAt ? Date.parse(taskClaimedAt) || 0 : 0;
          if (!hasActiveSharedPeer && claimedMs > 0) {
            const otherNorm = (otherLockedFiles || []).map((p) => normalizeRepoRelPath(p, root)).filter(Boolean);
            for (const mf of dirtyMain) {
              if (otherNorm.some((of) => pathsOverlap(mf, of))) continue;
              try {
                const st = fs.lstatSync(path.join(root, mf));
                if (st.mtimeMs >= claimedMs - 500) recentMainDirty.push(mf);
              } catch {
                // ignore deleted files unless explicitly locked
              }
            }
          }
          const suspect = [...new Set([...lockedOverlap, ...recentMainDirty])].sort();
          if (suspect.length > 0) {
            return {
              ok: false,
              code: "WORKTREE_EMPTY_MAIN_DIRTY",
              merged: false,
              mergeCommit: null,
              files: [],
              conflicts: suspect,
              baseBranch: targetBase,
              detail: `Worktree ${wtDir} (${branch}) has 0 commits ahead of HEAD, while main working tree has uncommitted changes (${suspect.join(", ")}). It looks like edits were written to main repo instead of WorktreePath (${wtDir}). Copy/apply your changes into ${wtDir}, re-run tests there, and re-run swarmctl done.`,
              worktree: { ...worktree, branch, status: "blocked", lastConflicts: suspect },
            };
          }
        }
      }
      cleanupTaskWorktree({ project: root, worktree: { ...worktree, branch }, deleteBranch: true });
      return {
        ok: true,
        code: "NO_CHANGES",
        merged: true,
        noChanges: true,
        mergeCommit: currentHead,
        files: [],
        conflicts: [],
        detail: `Branch ${branch} has 0 commits ahead of HEAD; cleaned up worktree.`,
        worktree: {
          ...worktree,
          branch,
          status: "merged",
          mergeCommit: currentHead,
          mergedAt: now(),
          files: [],
          noChanges: true,
        },
      };
    }

    const mbRes = runGit(root, ["merge-base", "HEAD", branch]);
    const mergeBase = mbRes.ok && mbRes.stdout.trim() ? mbRes.stdout.trim() : worktree.baseCommit || "HEAD";
    const branchChangedFiles = parseLines(
      runGit(root, ["-c", "core.quotepath=false", "diff", "--name-only", mergeBase, branch]).stdout,
    );

    // 4. Pre-merge dirty-main overlap guard
    const mainStatus = runGit(root, ["-c", "core.quotepath=false", "status", "--porcelain", "-uall"]);
    if (mainStatus.ok && mainStatus.stdout.trim() !== "") {
      const dirtyMainFiles = parsePorcelainPaths(mainStatus.stdout);
      const overlapping = [];
      for (const bf of branchChangedFiles) {
        for (const mf of dirtyMainFiles) {
          if (pathsOverlap(bf, mf)) {
            overlapping.push(bf);
            break;
          }
        }
      }
      if (overlapping.length > 0) {
        const sortedOverlap = [...new Set(overlapping)].sort();
        return {
          ok: false,
          code: "MAIN_TREE_DIRTY_OVERLAP",
          merged: false,
          mergeCommit: null,
          files: branchChangedFiles,
          conflicts: sortedOverlap,
          baseBranch: targetBase,
          detail: `Main working tree has uncommitted changes overlapping with task #${taskId}: ${sortedOverlap.join(", ")}. Main repo and worktree were left untouched.`,
          worktree: { ...worktree, branch, status: "blocked", lastConflicts: sortedOverlap },
        };
      }
    }

    // 5. Merge branch into main (--no-ff)
    const mergeMsg = `swarm(${swarm}): merge task #${taskId} (${agent || "worker"})`;
    const mergeRes = runGit(root, [...gitCommitIdentityArgs(root), "merge", "--no-ff", "-m", mergeMsg, branch]);

    if (mergeRes.ok) {
      const mergeCommit = runGit(root, ["rev-parse", "HEAD"]).stdout.trim();
      cleanupTaskWorktree({ project: root, worktree: { ...worktree, branch }, deleteBranch: true });
      return {
        ok: true,
        code: "MERGED",
        merged: true,
        mergeCommit,
        files: branchChangedFiles,
        conflicts: [],
        detail: `Merged ${branch} into ${targetBase} as ${mergeCommit.slice(0, 8)}`,
        worktree: {
          ...worktree,
          branch,
          status: "merged",
          mergeCommit,
          mergedAt: now(),
          files: branchChangedFiles,
        },
      };
    }

    // Merge failed: capture conflict paths, abort immediately to keep main spotless, preserve worktree & branch!
    const conflicts = parseLines(
      runGit(root, ["-c", "core.quotepath=false", "diff", "--name-only", "--diff-filter=U"]).stdout,
    );
    if (runGit(root, ["rev-parse", "--verify", "-q", "MERGE_HEAD"]).ok) {
      runGit(root, ["merge", "--abort"]);
    }

    const rawErr = `${mergeRes.stderr || ""}\n${mergeRes.stdout || ""}`.trim();
    const looksDirtyOverwrite =
      conflicts.length === 0 && /local changes|untracked working tree files|would be overwritten/i.test(rawErr);
    const code = looksDirtyOverwrite ? "MAIN_TREE_DIRTY_OVERLAP" : "MERGE_CONFLICT";
    const remediation =
      code === "MERGE_CONFLICT"
        ? `Run: git -C "${wtDir}" merge ${targetBase} -> resolve conflicts -> re-run tests -> git -C "${wtDir}" add -A && git -C "${wtDir}" commit --no-edit -> re-run swarmctl done`
        : `Commit or clear overlapping local edits in main repo (${root}), then re-run swarmctl done.`;
    const errSummary = rawErr.split(/\r?\n/).filter(Boolean).slice(0, 4).join(" | ");
    const detail = [
      conflicts.length ? `Conflicting files: ${conflicts.join(", ")}.` : errSummary || "git merge failed.",
      remediation,
    ].join(" ");

    return {
      ok: false,
      code,
      merged: false,
      mergeCommit: null,
      files: branchChangedFiles,
      conflicts,
      baseBranch: targetBase,
      detail,
      worktree: {
        ...worktree,
        branch,
        status: code === "MERGE_CONFLICT" ? "conflict" : "blocked",
        lastConflicts: conflicts,
      },
    };
  } finally {
    releaseMergeLock(lockDir);
  }
}
