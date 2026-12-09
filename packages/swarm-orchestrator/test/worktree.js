// Comprehensive tests for git worktree isolation engine (worktree.js),
// store worktree path resolution (store.js), board isolation policy (board.js),
// and CLI lifecycle (swarmctl.js).
// All git operations run strictly inside temporary directories in os.tmpdir().

import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { ISOLATION_MODES, changedFiles, isWorktreeIsolation, isolationPolicy } from "../src/board.js";
import { detectProject, projectRoot } from "../src/store.js";
import { runSwarmCtl } from "../src/swarmctl.js";
import {
  ensureWorktreeExcluded,
  isGitRepoWithHead,
  resolveMainRepoRoot,
  sanitizeRefSegment,
  taskBranchName,
  taskWorktreeDir,
} from "../src/worktree.js";

const SWARMCTL_BIN = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "src", "swarmctl.js");
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-worktree-test-"));
const prevHome = process.env.SWARM_MCP_HOME;
const prevNoDash = process.env.SWARM_NO_DASHBOARD;
const prevNoNotify = process.env.SWARM_NO_NOTIFY;

process.env.SWARM_MCP_HOME = path.join(tmp, ".swarm-mcp");
process.env.SWARM_NO_DASHBOARD = "1";
process.env.SWARM_NO_NOTIFY = "1";

function git(dir, ...args) {
  return execFileSync("git", ["-C", dir, ...args], {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
  });
}

function gitOk(dir, ...args) {
  try {
    git(dir, ...args);
    return true;
  } catch {
    return false;
  }
}

function initTempGitRepo(name, extraFiles = {}) {
  const dir = path.join(tmp, name);
  fs.mkdirSync(dir, { recursive: true });
  git(dir, "init", "-q");
  git(dir, "config", "user.name", "Test User");
  git(dir, "config", "user.email", "test@example.com");
  git(dir, "config", "commit.gpgsign", "false");
  // Include trailing-slash ignore patterns (most common real-world .gitignore style!)
  fs.writeFileSync(path.join(dir, ".gitignore"), ".venv/\nvenv/\nnode_modules/\n");
  fs.writeFileSync(path.join(dir, "README.md"), "# Test Repo\n");
  for (const [rel, content] of Object.entries(extraFiles)) {
    const full = path.join(dir, rel);
    fs.mkdirSync(path.dirname(full), { recursive: true });
    fs.writeFileSync(full, content);
  }
  git(dir, "add", "-A");
  git(dir, "commit", "-qm", "initial commit");
  const branch = git(dir, "symbolic-ref", "--short", "HEAD").trim();
  return { dir, branch };
}

async function ctl(args, stdinText = null) {
  let out = "";
  let err = "";
  const code = await runSwarmCtl(args, {
    stdout: { write: (s) => { out += s; } },
    stderr: { write: (s) => { err += s; } },
    stdinText,
  });
  return { code, out, err };
}

try {
  // -------------------------------------------------------------------------
  // 0. Pure helper & ref-sanitization contracts (including Chinese swarm names)
  // -------------------------------------------------------------------------
  {
    assert.deepEqual(ISOLATION_MODES, ["worktree", "shared"]);
    assert.deepEqual(isolationPolicy({}), { mode: "worktree", source: "default", explicit: null });
    assert.equal(isWorktreeIsolation({}), true);
    assert.deepEqual(isolationPolicy({ isolationMode: "shared" }), {
      mode: "shared",
      source: "explicit",
      explicit: "shared",
    });
    assert.equal(isWorktreeIsolation({ isolationMode: "shared" }), false);
    assert.deepEqual(isolationPolicy({ isolationMode: "worktree" }), {
      mode: "worktree",
      source: "explicit",
      explicit: "worktree",
    });

    const { dir: refRepo } = initTempGitRepo("ref-check-repo");
    const samples = [
      "default",
      "wave-demo",
      "alpha通用底座实现",
      "用户认证重构",
      "另一个中文看板",
      "weird..name~1^2:foo?bar*baz[0]\\end.lock",
      "   ---...   ",
    ];
    const seen = new Set();
    for (const s of samples) {
      const seg = sanitizeRefSegment(s);
      const br = taskBranchName(s, 7);
      assert.ok(/^[a-z0-9][a-z0-9_-]*$/.test(seg), `segment not ASCII-safe: "${seg}" from "${s}"`);
      assert.equal(gitOk(refRepo, "check-ref-format", "--branch", br), true, `invalid git branch ref: ${br}`);
      seen.add(seg);
    }
    assert.equal(seen.size, samples.length, "distinct swarm names (including Chinese) must never collide");
    assert.notEqual(
      sanitizeRefSegment("用户认证重构"),
      sanitizeRefSegment("另一个中文看板"),
      "two different pure-Chinese swarms must produce different ref segments",
    );
    assert.match(sanitizeRefSegment("alpha通用底座实现"), /^alpha-[0-9a-f]{8}$/);

    const wtPath = taskWorktreeDir(refRepo, 42);
    assert.ok(wtPath.endsWith("/.swarm/worktrees/t42"));
    assert.equal(resolveMainRepoRoot(wtPath), path.resolve(refRepo));
    assert.equal(resolveMainRepoRoot(path.join(wtPath, "src", "nested", "file.js")), path.resolve(refRepo));
  }

  // -------------------------------------------------------------------------
  // 1. isolationPolicy defaults to worktree & toggles via swarmctl config
  // -------------------------------------------------------------------------
  {
    const { dir } = initTempGitRepo("repo-config");
    const base = ["--project", dir, "--swarm", "cfg-demo"];
    const j = await ctl(["join", ...base, "--agent", "mgr", "--role", "manager", "--goal", "Test config"]);
    assert.equal(j.code, 0);
    assert.match(j.out, /Isolation: worktree \(default\)/);

    const c0 = JSON.parse((await ctl(["config", ...base, "--json"])).out);
    assert.equal(c0.isolationMode, "worktree");
    assert.equal(c0.isolationSource, "default");
    assert.equal(c0.isolationExplicit, null);

    const cShared = JSON.parse((await ctl(["config", ...base, "--isolation", "shared", "--json"])).out);
    assert.equal(cShared.isolationMode, "shared");
    assert.equal(cShared.isolationSource, "explicit");
    assert.equal(cShared.isolationExplicit, "shared");

    const stShared = await ctl(["status", ...base]);
    assert.match(stShared.out, /\[isolation: shared\]/);

    const cWt = JSON.parse((await ctl(["config", ...base, "--isolation", "worktree", "--json"])).out);
    assert.equal(cWt.isolationMode, "worktree");
    assert.equal(cWt.isolationSource, "explicit");

    const cAuto = JSON.parse((await ctl(["config", ...base, "--isolation", "auto", "--json"])).out);
    assert.equal(cAuto.isolationMode, "worktree");
    assert.equal(cAuto.isolationSource, "default");
    assert.equal(cAuto.isolationExplicit, null);
  }

  // -------------------------------------------------------------------------
  // 2. Non-git temp dir (and empty git repo with no HEAD) gracefully skip worktree
  // -------------------------------------------------------------------------
  {
    const nonGit = path.join(tmp, "non-git-dir");
    fs.mkdirSync(nonGit, { recursive: true });
    assert.equal(isGitRepoWithHead(nonGit).ok, false);

    const base = ["--project", nonGit, "--swarm", "nongit-demo"];
    assert.equal((await ctl(["join", ...base, "--agent", "mgr", "--role", "manager", "--goal", "Non-git"])).code, 0);
    assert.equal((await ctl(["create", ...base, "--agent", "mgr", "--title", "Plain edit"])).code, 0);
    const cl = await ctl(["claim", ...base, "--agent", "w1"]);
    assert.equal(cl.code, 0);
    assert.match(cl.out, /WORKSPACE MODE: SHARED/);
    assert.equal(fs.existsSync(path.join(nonGit, ".swarm", "worktrees")), false);
    const dn = await ctl(["done", ...base, "--agent", "w1", "--task", "1", "--summary", "done in non-git"]);
    assert.equal(dn.code, 0);
    assert.match(dn.out, /\[SWARM_DONE\] #1/);

    // Git repo initialized with 0 commits also skips gracefully
    const emptyGit = path.join(tmp, "empty-git-no-head");
    fs.mkdirSync(emptyGit, { recursive: true });
    git(emptyGit, "init", "-q");
    assert.equal(isGitRepoWithHead(emptyGit).ok, false);
    const eBase = ["--project", emptyGit, "--swarm", "nohead"];
    assert.equal((await ctl(["join", ...eBase, "--agent", "mgr", "--role", "manager", "--goal", "No head"])).code, 0);
    assert.equal((await ctl(["create", ...eBase, "--agent", "mgr", "--title", "Init commit"])).code, 0);
    const eCl = await ctl(["claim", ...eBase, "--agent", "w1"]);
    assert.equal(eCl.code, 0);
    assert.match(eCl.out, /WORKSPACE MODE: SHARED/);
    assert.equal((await ctl(["done", ...eBase, "--agent", "w1", "--task", "1", "--summary", "ok"])).code, 0);
  }

  // -------------------------------------------------------------------------
  // 3 & 4. True parallel 2-worktree isolation + symlinked deps + serialized merge-on-done + DAG visibility
  // -------------------------------------------------------------------------
  {
    const { dir } = initTempGitRepo("repo-parallel", {
      "src/base.js": "export const base = 1;\n",
      "subapp/index.js": "export const sub = true;\n",
    });
    // Create ignored dependency dirs in main repo
    fs.mkdirSync(path.join(dir, ".venv", "bin"), { recursive: true });
    fs.writeFileSync(path.join(dir, ".venv", "bin", "python"), "#!/bin/sh\n");
    fs.mkdirSync(path.join(dir, "node_modules", "pkg"), { recursive: true });
    fs.writeFileSync(path.join(dir, "node_modules", "pkg", "index.js"), "module.exports = 42;\n");
    fs.mkdirSync(path.join(dir, "subapp", "node_modules", "dep"), { recursive: true });
    fs.writeFileSync(path.join(dir, "subapp", "node_modules", "dep", "index.js"), "module.exports = 99;\n");

    const origGitignore = fs.readFileSync(path.join(dir, ".gitignore"), "utf8");
    const base = ["--project", dir, "--swarm", "并行隔离验证"];
    assert.equal((await ctl(["join", ...base, "--agent", "mgr", "--role", "manager", "--goal", "Parallel"])).code, 0);

    const tasksJson = JSON.stringify([
      { title: "Worker A feature", description: "Create src/a.js" },
      { title: "Worker B feature", description: "Create src/b.js" },
      { title: "Downstream integration", description: "Verify A+B together", depends_on: ["$1", "$2"] },
    ]);
    assert.equal((await ctl(["create", ...base, "--agent", "mgr"], tasksJson)).code, 0);

    const claimA = await ctl(["claim", ...base, "--agent", "wA"]);
    assert.equal(claimA.code, 0);
    assert.match(claimA.out, /WORKTREE ISOLATION: ACTIVE/);
    const wtA = taskWorktreeDir(dir, 1);
    assert.ok(claimA.out.includes(wtA));

    const claimB = await ctl(["claim", ...base, "--agent", "wB"]);
    assert.equal(claimB.code, 0);
    assert.match(claimB.out, /WORKTREE ISOLATION: ACTIVE/);
    const wtB = taskWorktreeDir(dir, 2);
    assert.ok(claimB.out.includes(wtB));

    // Verify status displays [isolation: worktree] and [wt: <branch>]
    const stMid = await ctl(["status", ...base]);
    assert.match(stMid.out, /\[isolation: worktree\]/);
    assert.match(stMid.out, new RegExp(`\\[wt: ${taskBranchName("并行隔离验证", 1)}\\]`));
    assert.match(stMid.out, new RegExp(`\\[wt: ${taskBranchName("并行隔离验证", 2)}\\]`));

    // Verify .git/info/exclude keeps main repo 100% clean AND tracked .gitignore untouched
    const excludeContent = fs.readFileSync(path.join(dir, ".git", "info", "exclude"), "utf8");
    assert.ok(excludeContent.includes(".swarm/worktrees/"), ".git/info/exclude must contain .swarm/worktrees/");
    assert.equal(fs.readFileSync(path.join(dir, ".gitignore"), "utf8"), origGitignore, "tracked .gitignore must never be mutated");
    assert.equal(git(dir, "status", "--porcelain").trim(), "", "main repo git status must stay 100% clean");

    // Verify ignored .venv, node_modules, and subapp/node_modules are symlinked into worktrees without polluting git status
    for (const wt of [wtA, wtB]) {
      assert.equal(fs.lstatSync(path.join(wt, ".venv")).isSymbolicLink(), true, ".venv must be symlinked");
      assert.equal(fs.lstatSync(path.join(wt, "node_modules")).isSymbolicLink(), true, "node_modules must be symlinked");
      assert.equal(fs.lstatSync(path.join(wt, "subapp", "node_modules")).isSymbolicLink(), true, "subapp/node_modules must be symlinked");
      assert.equal(git(wt, "status", "--porcelain").trim(), "", "symlinked ignored deps must NOT show up in worktree git status");
    }

    // Worker A writes a deliberate syntax-broken file inside t1; Worker B's t2 must NOT see it!
    fs.writeFileSync(path.join(wtA, "src", "broken_a.js"), "export const broken = (((;\n");
    assert.equal(fs.existsSync(path.join(wtB, "src", "broken_a.js")), false, "t2 must be completely isolated from t1's broken file");
    assert.equal(fs.existsSync(path.join(dir, "src", "broken_a.js")), false, "main repo must not see t1's uncommitted file");

    // Worker A fixes t1 (replaces broken file with valid src/a.js); Worker B creates src/b.js
    fs.unlinkSync(path.join(wtA, "src", "broken_a.js"));
    fs.writeFileSync(path.join(wtA, "src", "a.js"), "export const a = 'from-A';\n");
    fs.writeFileSync(path.join(wtB, "src", "b.js"), "export const b = 'from-B';\n");

    // Test concurrent done calls (serialized via .swarm/.merge.lock!)
    const [doneA, doneB] = await Promise.all([
      ctl(["done", ...base, "--agent", "wA", "--task", "1", "--summary", "Added a.js"]),
      ctl(["done", ...base, "--agent", "wB", "--task", "2", "--summary", "Added b.js"]),
    ]);
    assert.equal(doneA.code, 0, `doneA failed: ${doneA.out} ${doneA.err}`);
    assert.equal(doneB.code, 0, `doneB failed: ${doneB.out} ${doneB.err}`);
    assert.match(doneA.out, /\[SWARM_DONE\] #1 \[merged=[0-9a-f]{8}\]/);
    assert.match(doneB.out, /\[SWARM_DONE\] #2 \[merged=[0-9a-f]{8}\]/);

    // Worktrees & task branches cleaned up, main has both files, symlinks targets untouched!
    assert.equal(fs.existsSync(wtA), false, "t1 worktree should be deleted after merge");
    assert.equal(fs.existsSync(wtB), false, "t2 worktree should be deleted after merge");
    assert.equal(gitOk(dir, "show-ref", "--verify", "--quiet", `refs/heads/${taskBranchName("并行隔离验证", 1)}`), false);
    assert.equal(gitOk(dir, "show-ref", "--verify", "--quiet", `refs/heads/${taskBranchName("并行隔离验证", 2)}`), false);
    assert.equal(fs.readFileSync(path.join(dir, "src", "a.js"), "utf8"), "export const a = 'from-A';\n");
    assert.equal(fs.readFileSync(path.join(dir, "src", "b.js"), "utf8"), "export const b = 'from-B';\n");
    assert.equal(fs.readFileSync(path.join(dir, "node_modules", "pkg", "index.js"), "utf8"), "module.exports = 42;\n");

    // Verify changedFiles() & persisted task files reflect exact merged files
    const stAfter = JSON.parse((await ctl(["status", ...base, "--json"])).out);
    const t1 = stAfter.tasks.find((t) => t.id === 1);
    const t2 = stAfter.tasks.find((t) => t.id === 2);
    assert.deepEqual(t1.files, ["src/a.js"]);
    assert.deepEqual(t2.files, ["src/b.js"]);
    assert.ok(t1.mergeCommit && t2.mergeCommit);
    assert.deepEqual(changedFiles({ project: dir, locks: {} }, t1), ["src/a.js"]);

    // Worker C claims downstream #3 -> t3 immediately contains BOTH Worker A's and Worker B's files!
    const claimC = await ctl(["claim", ...base, "--agent", "wC"]);
    assert.equal(claimC.code, 0);
    const wtC = taskWorktreeDir(dir, 3);
    assert.equal(fs.readFileSync(path.join(wtC, "src", "a.js"), "utf8"), "export const a = 'from-A';\n");
    assert.equal(fs.readFileSync(path.join(wtC, "src", "b.js"), "utf8"), "export const b = 'from-B';\n");

    // No-changes done on #3 cleans up worktree & branch cleanly
    const doneC = await ctl(["done", ...base, "--agent", "wC", "--task", "3", "--summary", "Verified A+B"]);
    assert.equal(doneC.code, 0);
    assert.equal(fs.existsSync(wtC), false);
    assert.equal(git(dir, "status", "--porcelain").trim(), "");
  }

  // -------------------------------------------------------------------------
  // 5. Merge conflict Fail-Closed + self-recovery (plus --review preflight check)
  // -------------------------------------------------------------------------
  {
    const { dir, branch } = initTempGitRepo("repo-conflict", {
      "shared.txt": "line1: original\nline2: keep\n",
    });
    const base = ["--project", dir, "--swarm", "conflict-demo"];
    assert.equal((await ctl(["join", ...base, "--agent", "mgr", "--role", "manager", "--goal", "Conflict test"])).code, 0);
    assert.equal(
      (
        await ctl(
          ["create", ...base, "--agent", "mgr"],
          JSON.stringify([
            { title: "Edit line 1 to A" },
            { title: "Edit line 1 to B" },
          ]),
        )
      ).code,
      0,
    );

    assert.equal((await ctl(["claim", ...base, "--agent", "w1"])).code, 0);
    assert.equal((await ctl(["claim", ...base, "--agent", "w2"])).code, 0);
    assert.equal((await ctl(["lock", ...base, "--agent", "w2", "--task", "2", "shared.txt"])).code, 0);

    const wt1 = taskWorktreeDir(dir, 1);
    const wt2 = taskWorktreeDir(dir, 2);
    fs.writeFileSync(path.join(wt1, "shared.txt"), "line1: from-task-1\nline2: keep\n");
    fs.writeFileSync(path.join(wt2, "shared.txt"), "line1: from-task-2\nline2: keep\n");

    // Task 1 merges cleanly
    const d1 = await ctl(["done", ...base, "--agent", "w1", "--task", "1", "--summary", "Updated line 1"]);
    assert.equal(d1.code, 0);
    assert.equal(fs.readFileSync(path.join(dir, "shared.txt"), "utf8"), "line1: from-task-1\nline2: keep\n");

    // Task 2 hits MERGE_CONFLICT -> fails with exit 1, main repo spotless, worktree & locks intact!
    const d2Conflict = await ctl(["done", ...base, "--agent", "w2", "--task", "2", "--summary", "Conflict attempt"]);
    assert.equal(d2Conflict.code, 1, "conflicting merge must fail with exit 1");
    assert.match(d2Conflict.out, /\[SWARM_MERGE_CONFLICT\]/);
    assert.match(d2Conflict.out, /shared\.txt/);

    // Main repo MUST be 100% spotless: no MERGE_HEAD, no conflict markers, clean status
    assert.equal(gitOk(dir, "rev-parse", "--verify", "-q", "MERGE_HEAD"), false, "MERGE_HEAD must not exist after abort");
    assert.equal(git(dir, "status", "--porcelain").trim(), "", "main repo must be completely clean after abort");
    assert.equal(fs.readFileSync(path.join(dir, "shared.txt"), "utf8"), "line1: from-task-1\nline2: keep\n");

    // Task 2 remains in_progress, worktree exists, lock preserved
    assert.equal(fs.existsSync(wt2), true, "conflicting worktree must be preserved");
    const stMid = JSON.parse((await ctl(["status", ...base, "--json"])).out);
    const t2Mid = stMid.tasks.find((t) => t.id === 2);
    assert.equal(t2Mid.status, "in_progress");
    assert.equal(t2Mid.worktree.status, "conflict");
    assert.equal(stMid.locks.length, 1, "locks must stay held when merge fails");

    // Enable review gate briefly to verify preflight blocks BEFORE touching git
    assert.equal((await ctl(["config", ...base, "--require-review", "on"])).code, 0);
    const d2NoRev = await ctl(["done", ...base, "--agent", "w2", "--task", "2", "--summary", "no review"]);
    assert.equal(d2NoRev.code, 1);
    assert.match(d2NoRev.out, /\[SWARM_REVIEW_REQUIRED\]/);
    assert.equal((await ctl(["config", ...base, "--require-review", "off"])).code, 0);

    // Self-recovery: Worker 2 merges main inside t2, resolves conflict, commits, re-runs swarmctl done
    assert.equal(gitOk(wt2, "merge", branch), false, "merge inside t2 should surface the conflict");
    fs.writeFileSync(path.join(wt2, "shared.txt"), "line1: merged-task-1-and-2\nline2: keep\n");
    git(wt2, "add", "shared.txt");
    git(wt2, "commit", "--no-edit");

    const d2Resolved = await ctl(["done", ...base, "--agent", "w2", "--task", "2", "--summary", "Resolved conflict"]);
    assert.equal(d2Resolved.code, 0, `resolved merge should succeed: ${d2Resolved.out}`);
    assert.match(d2Resolved.out, /\[SWARM_DONE\] #2 \[merged=[0-9a-f]{8}\]/);
    assert.equal(fs.existsSync(wt2), false, "t2 worktree cleaned up after resolved merge");
    assert.equal(fs.readFileSync(path.join(dir, "shared.txt"), "utf8"), "line1: merged-task-1-and-2\nline2: keep\n");
    assert.equal(git(dir, "status", "--porcelain").trim(), "");
  }

  // -------------------------------------------------------------------------
  // 6. Dirty main working tree overlap guard (blocks overlap, allows unrelated dirty file)
  // -------------------------------------------------------------------------
  {
    const { dir } = initTempGitRepo("repo-dirty-main", {
      "shared.txt": "clean\n",
      "unrelated.txt": "keep\n",
    });
    const base = ["--project", dir, "--swarm", "dirty-guard"];
    assert.equal((await ctl(["join", ...base, "--agent", "mgr", "--role", "manager", "--goal", "Dirty guard"])).code, 0);
    assert.equal(
      (
        await ctl(
          ["create", ...base, "--agent", "mgr"],
          JSON.stringify([
            { title: "Touch shared.txt" },
            { title: "Touch disjoint.txt" },
          ]),
        )
      ).code,
      0,
    );

    assert.equal((await ctl(["claim", ...base, "--agent", "w1"])).code, 0);
    assert.equal((await ctl(["claim", ...base, "--agent", "w2"])).code, 0);

    const wt1 = taskWorktreeDir(dir, 1);
    const wt2 = taskWorktreeDir(dir, 2);
    fs.writeFileSync(path.join(wt1, "shared.txt"), "worker1 edit\n");
    fs.writeFileSync(path.join(wt2, "disjoint.txt"), "worker2 new file\n");

    // Main repo gets uncommitted human edit in shared.txt
    fs.writeFileSync(path.join(dir, "shared.txt"), "human uncommitted edit\n");

    // Task 1 overlaps with dirty main shared.txt -> BLOCKED without touching main's edits!
    const d1Blocked = await ctl(["done", ...base, "--agent", "w1", "--task", "1", "--summary", "edit shared"]);
    assert.equal(d1Blocked.code, 1);
    assert.match(d1Blocked.out, /\[SWARM_MERGE_BLOCKED\]/);
    assert.match(d1Blocked.out, /MAIN_TREE_DIRTY_OVERLAP/);
    assert.match(d1Blocked.out, /shared\.txt/);
    assert.equal(fs.readFileSync(path.join(dir, "shared.txt"), "utf8"), "human uncommitted edit\n");
    assert.equal(fs.existsSync(wt1), true, "blocked worktree must remain intact");

    // Task 2 touches ONLY disjoint.txt -> merges cleanly even while shared.txt is dirty in main!
    const d2Ok = await ctl(["done", ...base, "--agent", "w2", "--task", "2", "--summary", "add disjoint"]);
    assert.equal(d2Ok.code, 0, `disjoint merge should pass: ${d2Ok.out}`);
    assert.equal(fs.readFileSync(path.join(dir, "disjoint.txt"), "utf8"), "worker2 new file\n");
    assert.equal(fs.readFileSync(path.join(dir, "shared.txt"), "utf8"), "human uncommitted edit\n");
  }

  // -------------------------------------------------------------------------
  // 7. Handover checkpoint (--status todo) preserves WIP + --status cancelled cleans worktree
  // -------------------------------------------------------------------------
  {
    const { dir } = initTempGitRepo("repo-handover");
    const base = ["--project", dir, "--swarm", "handover-demo"];
    assert.equal((await ctl(["join", ...base, "--agent", "mgr", "--role", "manager", "--goal", "Handover"])).code, 0);
    assert.equal(
      (
        await ctl(
          ["create", ...base, "--agent", "mgr"],
          JSON.stringify([
            { title: "Long task with handover" },
            { title: "Cancelled task" },
          ]),
        )
      ).code,
      0,
    );

    assert.equal((await ctl(["claim", ...base, "--agent", "w1"])).code, 0);
    const wt1 = taskWorktreeDir(dir, 1);
    fs.writeFileSync(path.join(wt1, "partial.txt"), "part 1 by w1\n");

    // Handover via --status todo -> commits WIP and keeps worktree alive
    const ho = await ctl(["done", ...base, "--agent", "w1", "--task", "1", "--status", "todo", "--summary", "Saved partial.txt"]);
    assert.equal(ho.code, 0);
    assert.equal(fs.existsSync(wt1), true, "handover must keep worktree directory alive");
    assert.equal(git(wt1, "status", "--porcelain").trim(), "", "WIP must be committed in worktree");
    assert.match(git(wt1, "log", "-1", "--pretty=%s"), /\[WIP handover\] task #1/);

    // Worker 2 claims #1 -> reuses t1 with Worker 1's partial file intact!
    const cl2 = await ctl(["claim", ...base, "--agent", "w2", "--task", "1"]);
    assert.equal(cl2.code, 0);
    assert.ok(cl2.out.includes(wt1));
    assert.equal(fs.readFileSync(path.join(wt1, "partial.txt"), "utf8"), "part 1 by w1\n");

    // Worker 2 completes the file and finishes -> merges both w1 & w2 work to main
    fs.appendFileSync(path.join(wt1, "partial.txt"), "part 2 by w2\n");
    const dn2 = await ctl(["done", ...base, "--agent", "w2", "--task", "1", "--summary", "Completed"]);
    assert.equal(dn2.code, 0);
    assert.equal(fs.readFileSync(path.join(dir, "partial.txt"), "utf8"), "part 1 by w1\npart 2 by w2\n");
    assert.equal(fs.existsSync(wt1), false);

    // Cancelled task cleans up worktree dir while preserving branch as backup
    assert.equal((await ctl(["claim", ...base, "--agent", "w3", "--task", "2"])).code, 0);
    const wt2 = taskWorktreeDir(dir, 2);
    fs.writeFileSync(path.join(wt2, "draft.txt"), "draft\n");
    git(wt2, "add", "-A");
    git(wt2, "commit", "-qm", "draft commit");
    const br2 = taskBranchName("handover-demo", 2);
    const can = await ctl(["done", ...base, "--agent", "w3", "--task", "2", "--status", "cancelled", "--summary", "dropped"]);
    assert.equal(can.code, 0);
    assert.equal(fs.existsSync(wt2), false, "cancelled task should remove worktree dir");
    assert.equal(gitOk(dir, "show-ref", "--verify", "--quiet", `refs/heads/${br2}`), true, "cancelled task must preserve branch as backup");
  }

  // -------------------------------------------------------------------------
  // 8. Per-task isolation: "shared" override & claim --shared / --no-worktree
  // -------------------------------------------------------------------------
  {
    const { dir } = initTempGitRepo("repo-per-task-shared");
    const base = ["--project", dir, "--swarm", "archive-mix"];
    assert.equal((await ctl(["join", ...base, "--agent", "mgr", "--role", "manager", "--goal", "Mixed"])).code, 0);
    assert.equal(
      (
        await ctl(
          ["create", ...base, "--agent", "mgr"],
          JSON.stringify([
            { title: "Archive task", isolation: "shared" },
            { title: "Regular task" },
          ]),
        )
      ).code,
      0,
    );

    // Task #1 has isolation: "shared" -> runs in main repo without creating t1 worktree
    const cl1 = await ctl(["claim", ...base, "--agent", "w1"]);
    assert.equal(cl1.code, 0);
    assert.match(cl1.out, /WORKSPACE MODE: SHARED/);
    assert.equal(fs.existsSync(taskWorktreeDir(dir, 1)), false);
    assert.equal((await ctl(["done", ...base, "--agent", "w1", "--task", "1", "--summary", "archived"])).code, 0);

    // Task #2 claimed with --no-worktree also runs in shared mode
    const cl2 = await ctl(["claim", ...base, "--agent", "w2", "--no-worktree"]);
    assert.equal(cl2.code, 0);
    assert.match(cl2.out, /WORKSPACE MODE: SHARED/);
    assert.equal(fs.existsSync(taskWorktreeDir(dir, 2)), false);
    assert.equal((await ctl(["done", ...base, "--agent", "w2", "--task", "2", "--summary", "done shared"])).code, 0);
  }

  // -------------------------------------------------------------------------
  // 9. detectProject, projectRoot, & swarmctl lock from inside .swarm/worktrees/t1
  // -------------------------------------------------------------------------
  {
    const { dir } = initTempGitRepo("repo-cwd-detect", {
      "src/foo.py": "x = 1\n",
    });
    const base = ["--project", dir, "--swarm", "cwd-demo"];
    assert.equal((await ctl(["join", ...base, "--agent", "mgr", "--role", "manager", "--goal", "CWD test"])).code, 0);
    assert.equal((await ctl(["create", ...base, "--agent", "mgr", "--title", "Edit foo.py"])).code, 0);
    assert.equal((await ctl(["claim", ...base, "--agent", "w1"])).code, 0);

    const wt1 = taskWorktreeDir(dir, 1);
    const nestedWt = path.join(wt1, "src");
    assert.equal(detectProject(wt1), path.resolve(dir));
    assert.equal(detectProject(nestedWt), path.resolve(dir));
    assert.equal(projectRoot(wt1), path.resolve(dir));
    assert.equal(projectRoot(nestedWt), path.resolve(dir));

    // Spawn real CLI process with cwd = wt1 and NO --project flag -> resolves back to main repo & normalizes lock keys!
    const runFromWt = (cliArgs) =>
      spawnSync(process.execPath, [SWARMCTL_BIN, ...cliArgs], {
        cwd: wt1,
        encoding: "utf8",
        env: { ...process.env, SWARM_MCP_HOME: path.join(tmp, ".swarm-mcp") },
      });

    const lockAbs = runFromWt([
      "lock",
      "--swarm", "cwd-demo",
      "--agent", "w1",
      "--task", "1",
      path.join(wt1, "src", "foo.py"),
      ".swarm/worktrees/t1/src/bar.py",
    ]);
    assert.equal(lockAbs.status, 0, `lock from wt failed: ${lockAbs.stdout} ${lockAbs.stderr}`);
    assert.match(lockAbs.stdout, /\[SWARM_LOCKED\] src\/foo\.py, src\/bar\.py/);

    const stFromWt = runFromWt(["status", "--swarm", "cwd-demo", "--json"]);
    assert.equal(stFromWt.status, 0, `status from wt failed: ${stFromWt.stdout} ${stFromWt.stderr}`);
    const parsed = JSON.parse(stFromWt.stdout);
    assert.deepEqual(
      parsed.locks.map((l) => l.path).sort(),
      ["src/bar.py", "src/foo.py"],
      "locks stored from worktree must be repo-relative without .swarm/worktrees/t1/ prefix",
    );

    // Ensure idempotency of ensureWorktreeExcluded
    ensureWorktreeExcluded(dir);
    ensureWorktreeExcluded(dir);
    const excludeLines = fs
      .readFileSync(path.join(dir, ".git", "info", "exclude"), "utf8")
      .split(/\r?\n/)
      .filter((l) => l.trim() === ".swarm/worktrees/");
    assert.equal(excludeLines.length, 1, "ensureWorktreeExcluded must be idempotent");
  }

  console.log("worktree test passed");
} finally {
  if (prevHome === undefined) delete process.env.SWARM_MCP_HOME;
  else process.env.SWARM_MCP_HOME = prevHome;
  if (prevNoDash === undefined) delete process.env.SWARM_NO_DASHBOARD;
  else process.env.SWARM_NO_DASHBOARD = prevNoDash;
  if (prevNoNotify === undefined) delete process.env.SWARM_NO_NOTIFY;
  else process.env.SWARM_NO_NOTIFY = prevNoNotify;
  fs.rmSync(tmp, { recursive: true, force: true });
}
