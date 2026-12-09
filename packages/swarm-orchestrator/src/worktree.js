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
import path from "node:path";
import { execFileSync } from "node:child_process";

const MERGE_LOCK_STALE_MS = 60_000;
const MERGE_LOCK_TIMEOUT_MS = 20_000;
const GIT_TIMEOUT_MS = 30_000;
const ROOT_DEP_CANDIDATES = [".venv", "venv", "node_modules"];

const now = () => new Date().toISOString();
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function runGit(dir, args, { timeout = GIT_TIMEOUT_MS } = {}) {
  try {
    const stdout = execFileSync("git", ["-C", dir, ...args], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
      timeout,
      windowsHide: true,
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

function pathsOverlap(a, b) {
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
      linkIgnoredDeps(root, wtDir);
      return {
        ok: true,
        skipped: false,
        reused: true,
        worktree: {
          ...(existingWorktree || {}),
          path: wtDir,
          branch: curBranch || branch,
          baseBranch: existingWorktree?.baseBranch || gitInfo.branch,
          baseCommit: existingWorktree?.baseCommit || gitInfo.head,
          createdAt: existingWorktree?.createdAt || now(),
          status: "active",
        },
      };
    }
    // Another swarm is actively using .swarm/worktrees/t<id>; pick a non-colliding sibling dir.
    wtDir = path.join(root, ".swarm", "worktrees", `${sanitizeRefSegment(swarm)}-t${taskId}`).replace(/\\/g, "/");
    if (fs.existsSync(wtDir) && fs.existsSync(path.join(wtDir, ".git"))) {
      linkIgnoredDeps(root, wtDir);
      return {
        ok: true,
        skipped: false,
        reused: true,
        worktree: {
          ...(existingWorktree || {}),
          path: wtDir,
          branch,
          baseBranch: existingWorktree?.baseBranch || gitInfo.branch,
          baseCommit: existingWorktree?.baseCommit || gitInfo.head,
          createdAt: existingWorktree?.createdAt || now(),
          status: "active",
        },
      };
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
        const reusedPath = mountedAt.replace(/\\/g, "/");
        linkIgnoredDeps(root, reusedPath);
        return {
          ok: true,
          skipped: false,
          reused: true,
          worktree: {
            ...(existingWorktree || {}),
            path: reusedPath,
            branch,
            baseBranch: existingWorktree?.baseBranch || gitInfo.branch,
            baseCommit: existingWorktree?.baseCommit || gitInfo.head,
            createdAt: existingWorktree?.createdAt || now(),
            status: "active",
          },
        };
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
      const commitArgs = [...gitCommitIdentityArgs(wtDir), "commit", "-m", msg];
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
export async function mergeAndCleanupTaskWorktree({ project, swarm, taskId, agent, title = "", worktree }) {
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
