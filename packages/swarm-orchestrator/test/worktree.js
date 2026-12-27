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
import { runWaveRelayPhase } from "../src/supervisor/phases/wave_relay.js";
import { SupervisorCaseStore } from "../src/supervisor/case_store.js";
import { detectProject, openBoard, projectRoot } from "../src/store.js";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { runSwarmCtl } from "../src/swarmctl.js";
import {
  ensureWorktreeExcluded,
  isEphemeralDirtyPath,
  isGitRepoWithHead,
  resolveMainRepoRoot,
  sanitizeRefSegment,
  taskBranchName,
  taskWorktreeDir,
  verifyUpstreamLanded,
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

const claimedTokens = new Map();

function flagVal(args, name) {
  for (let i = 0; i < args.length; i++) {
    if (args[i] === `--${name}` && i + 1 < args.length) return args[i + 1];
    if (args[i].startsWith(`--${name}=`)) return args[i].slice(name.length + 3);
  }
  return "";
}

async function ctl(args, stdinText = null) {
  const cmd = args[0];
  const finalArgs = [...args];
  const hasExplicitToken = finalArgs.some((a) => a === "--claim-token" || a.startsWith("--claim-token=") || a === "--token" || a.startsWith("--token="));
  const proj = flagVal(finalArgs, "project");
  const sw = flagVal(finalArgs, "swarm") || "default";
  const ag = flagVal(finalArgs, "agent");
  const tid = flagVal(finalArgs, "task") || flagVal(finalArgs, "id");
  if (!hasExplicitToken && ["lock", "unlock", "progress", "done", "update"].includes(cmd)) {
    const tok = claimedTokens.get(`${proj}|${sw}|${ag}|${tid}`) || (!tid ? claimedTokens.get(`${proj}|${sw}|${ag}|*`) : null);
    if (tok) finalArgs.push("--claim-token", tok);
  }
  let out = "";
  let err = "";
  const code = await runSwarmCtl(finalArgs, {
    stdout: { write: (s) => { out += s; } },
    stderr: { write: (s) => { err += s; } },
    stdinText,
  });
  if (cmd === "claim" && code === 0) {
    const mTok = out.match(/ClaimToken\s*:\s*([a-f0-9]+)/i);
    const mTask = out.match(/TASK #(\d+)/);
    if (mTok && mTask) {
      claimedTokens.set(`${proj}|${sw}|${ag}|${mTask[1]}`, mTok[1]);
      claimedTokens.set(`${proj}|${sw}|${ag}|*`, mTok[1]);
    }
  } else if ((cmd === "done" || cmd === "update") && code === 0 && tid) {
    claimedTokens.delete(`${proj}|${sw}|${ag}|${tid}`);
    claimedTokens.delete(`${proj}|${sw}|${ag}|*`);
  }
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

    const wt1Tok = claimedTokens.get(`${dir}|cwd-demo|w1|1`);
    assert.ok(wt1Tok, "claim must have issued a ClaimToken for cwd-demo #1");
    const lockAbs = runFromWt([
      "lock",
      "--swarm", "cwd-demo",
      "--agent", "w1",
      "--task", "1",
      "--claim-token", wt1Tok,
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

  // -------------------------------------------------------------------------
  // 10. Shared upstream uncommitted edits -> Block switch & Block downstream worktree claim (direct + transitive)
  // -------------------------------------------------------------------------
  {
    const { dir } = initTempGitRepo("repo-uncommitted-upstream", {
      "src/dom_features.py": "def base_fn(): return 1\n",
      ".devbox/devbox.py": "def check(): return 0\n",
    });
    const base = ["--project", dir, "--swarm", "upstream-landing-repro"];
    assert.equal((await ctl(["join", ...base, "--agent", "mgr", "--role", "manager", "--goal", "Upstream gate"])).code, 0);
    assert.equal(
      (
        await ctl(
          ["create", ...base, "--agent", "mgr"],
          JSON.stringify([
            { title: "Layer 0 shared prep", isolation: "shared" },
            { title: "Layer 1A shared dom_features", isolation: "shared", depends_on: ["$1"] },
            { title: "Layer 2 scorer integration", depends_on: ["$2"] },
            { title: "Layer 3 test-owner verification", depends_on: ["$3"] },
          ]),
        )
      ).code,
      0,
    );

    // #1 finishes cleanly (no dirty edits)
    assert.equal((await ctl(["claim", ...base, "--agent", "w1", "--task", "1"])).code, 0);
    assert.equal((await ctl(["done", ...base, "--agent", "w1", "--task", "1", "--summary", "prep done"])).code, 0);

    // Board toggles to shared, #2 modifies dom_features.py & .devbox/devbox.py and closes done WITHOUT git commit
    assert.equal((await ctl(["config", ...base, "--isolation", "shared"])).code, 0);
    assert.equal((await ctl(["claim", ...base, "--agent", "w2", "--task", "2"])).code, 0);
    await new Promise((r) => setTimeout(r, 30));
    fs.writeFileSync(path.join(dir, "src/dom_features.py"), "def base_fn(): return 1\ndef extract_v2(): return 42\n");
    fs.writeFileSync(path.join(dir, ".devbox/devbox.py"), "def check(): return 0\ndef lint_files(): return 0\n");
    const done2 = await ctl(["done", ...base, "--agent", "w2", "--task", "2", "--summary", "added extract_v2 without commit"]);
    assert.equal(done2.code, 0);
    assert.match(done2.out, /\[UNCOMMITTED_IN_MAIN\]/);

    // Switching shared -> worktree while main has uncommitted edits MUST fail closed
    const swBlocked = await ctl(["config", ...base, "--isolation", "worktree"]);
    assert.equal(swBlocked.code, 1, "switching shared -> worktree with dirty main must fail");
    assert.match(swBlocked.out, /\[SWARM_WORKTREE_SWITCH_BLOCKED\]/);
    assert.match(swBlocked.out, /dom_features\.py/);
    assert.equal(JSON.parse((await ctl(["config", ...base, "--json"])).out).isolationMode, "shared");

    // Force-switch to worktree -> downstream #3 & transitive #4 MUST STILL BE BLOCKED until main commits!
    assert.equal((await ctl(["config", ...base, "--isolation", "worktree", "--force"])).code, 0);
    const stBlocked = await ctl(["status", ...base]);
    assert.match(stBlocked.out, /, 0 runnable,/);
    assert.match(stBlocked.out, /BLOCKED: upstream not landed in HEAD/);

    const cl3Anon = await ctl(["claim", ...base, "--agent", "w3"]);
    assert.equal(cl3Anon.code, 1, "anonymous claim must block when all todo tasks wait on uncommitted upstream");
    assert.match(cl3Anon.out, /\[SWARM_UPSTREAM_NOT_IN_HEAD\]/);
    assert.match(cl3Anon.out, /#2/);
    assert.match(cl3Anon.out, /dom_features\.py/);
    assert.equal(fs.existsSync(taskWorktreeDir(dir, 3)), false, "blocked claim must never create worktree");

    const cl3Explicit = await ctl(["claim", ...base, "--agent", "w3", "--task", "3"]);
    assert.equal(cl3Explicit.code, 1);
    assert.match(cl3Explicit.out, /\[SWARM_UPSTREAM_NOT_IN_HEAD\]/);

    // Verify task #3 stayed cleanly in `todo` with no assignee
    const store = await openBoard("upstream-landing-repro", dir);
    const midState = await store.view();
    assert.equal(midState.tasks.find((t) => t.id === 3).status, "todo");
    assert.equal(midState.tasks.find((t) => t.id === 3).assignee, null);

    // Transitive ancestor check (#4 -> #3 -> #2): even if #3 somehow marked done on stale HEAD, #4 catches #2!
    const fakeState = structuredClone(midState);
    fakeState.tasks.find((t) => t.id === 3).status = "done";
    fakeState.tasks.find((t) => t.id === 3).mergeCommit = git(dir, "rev-parse", "HEAD").trim();
    const transCheck = verifyUpstreamLanded(dir, fakeState, fakeState.tasks.find((t) => t.id === 4));
    assert.equal(transCheck.ok, false);
    assert.equal(transCheck.blockers[0].depId, 2);

    // Ephemeral Python cache must NOT falsely trigger dirty-main blocks after committing real files
    assert.equal(isEphemeralDirtyPath("src/__pycache__/dom_features.cpython-311.pyc"), true);
    assert.equal(isEphemeralDirtyPath(".devbox/devbox.py"), false);
    fs.mkdirSync(path.join(dir, "src/__pycache__"), { recursive: true });
    fs.writeFileSync(path.join(dir, "src/__pycache__/dom_features.cpython-311.pyc"), "bytecode");
    git(dir, "add", "src/dom_features.py", ".devbox/devbox.py");
    git(dir, "commit", "-qm", "land task 2 and devbox lint-files");

    // Now claim #3 succeeds cleanly (despite __pycache__/*.pyc) and wt3 has extract_v2!
    const cl3Ok = await ctl(["claim", ...base, "--agent", "w3"]);
    assert.equal(cl3Ok.code, 0, `claim #3 after main commit should pass: ${cl3Ok.out}`);
    const wt3 = taskWorktreeDir(dir, 3);
    assert.match(fs.readFileSync(path.join(wt3, "src/dom_features.py"), "utf8"), /extract_v2/);
  }

  // -------------------------------------------------------------------------
  // 11. Unmerged worktree upstream, non-ancestor mergeCommit, & MCP task_update worktree bypass block
  // -------------------------------------------------------------------------
  {
    const { dir, branch } = initTempGitRepo("repo-unmerged-wt-and-mcp", { "src/app.js": "export const x = 1;\n" });
    const base = ["--project", dir, "--swarm", "unmerged-wt-guard"];
    assert.equal((await ctl(["join", ...base, "--agent", "mgr", "--role", "manager", "--goal", "Unmerged guard"])).code, 0);
    assert.equal(
      (
        await ctl(
          ["create", ...base, "--agent", "mgr"],
          JSON.stringify([
            { title: "Upstream wt task" },
            { title: "Downstream wt task", depends_on: ["$1"] },
          ]),
        )
      ).code,
      0,
    );

    assert.equal((await ctl(["claim", ...base, "--agent", "w1", "--task", "1"])).code, 0);
    const wt1 = taskWorktreeDir(dir, 1);
    fs.writeFileSync(path.join(wt1, "src/app.js"), "export const x = 2;\n");

    // Verify MCP server refuses `task_update(status="done")` while t1 holds unmerged worktree!
    const mcpEntry = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "src", "index.js");
    const mcpClient = new Client({ name: "mcp-guard-tester", version: "1.0.0" });
    const mcpTransport = new StdioClientTransport({
      command: process.execPath,
      args: [mcpEntry],
      env: { ...process.env, SWARM_NO_UPDATE_CHECK: "1", SWARM_NO_DASHBOARD: "1" },
      cwd: dir,
    });
    await mcpClient.connect(mcpTransport);
    try {
      const joinMcp = await mcpClient.callTool({
        name: "swarm_join",
        arguments: { name: "mcp-w", role: "worker", swarm: "unmerged-wt-guard", project: dir },
      });
      assert.equal(Boolean(joinMcp.isError), false);
      const bypassDone = await mcpClient.callTool({
        name: "task_update",
        arguments: { task_id: 1, status: "done", result: "try bypassing worktree merge" },
      });
      assert.equal(bypassDone.isError, true, "MCP task_update(done) MUST refuse closing unmerged worktree task");
      assert.match(bypassDone.content.map((c) => c.text).join("\n"), /WORKTREE_UNMERGED/);
    } finally {
      await mcpClient.close().catch(() => {});
    }

    const store = await openBoard("unmerged-wt-guard", dir);
    await store.update((st) => {
      st.tasks.find((t) => t.id === 1).status = "done";
    });
    const blk1 = await ctl(["claim", ...base, "--agent", "w2", "--task", "2"]);
    assert.equal(blk1.code, 1);
    assert.match(blk1.out, /UPSTREAM_WORKTREE_UNMERGED/);

    const mcpClaimClient = new Client({ name: "mcp-claim-tester", version: "1.0.0" });
    await mcpClaimClient.connect(new StdioClientTransport({
      command: process.execPath,
      args: [mcpEntry],
      env: { ...process.env, SWARM_NO_UPDATE_CHECK: "1", SWARM_NO_DASHBOARD: "1" },
      cwd: dir,
    }));
    try {
      await mcpClaimClient.callTool({
        name: "swarm_join",
        arguments: { name: "w2", role: "worker", swarm: "unmerged-wt-guard", project: dir },
      });
      const mcpBlk = await mcpClaimClient.callTool({
        name: "task_claim",
        arguments: { task_id: 2, wait_seconds: 0 },
      });
      assert.equal(mcpBlk.isError, true);
      assert.match(mcpBlk.content.map((c) => c.text).join("\n"), /SWARM_UPSTREAM_NOT_IN_HEAD/);
    } finally {
      await mcpClaimClient.close().catch(() => {});
    }

    git(wt1, "add", "-A");
    git(wt1, "commit", "-qm", "unmerged branch commit");
    const sideSha = git(wt1, "rev-parse", "HEAD").trim();
    await store.update((st) => {
      const t1 = st.tasks.find((t) => t.id === 1);
      t1.worktree.status = "merged";
      t1.worktree.mergeCommit = sideSha;
      t1.mergeCommit = sideSha;
    });
    const blk2 = await ctl(["claim", ...base, "--agent", "w2", "--task", "2"]);
    assert.equal(blk2.code, 1);
    assert.match(blk2.out, /UPSTREAM_COMMIT_NOT_IN_HEAD/);

    await store.update((st) => {
      const t1 = st.tasks.find((t) => t.id === 1);
      t1.status = "in_progress";
      t1.worktree.status = "active";
      t1.mergeCommit = null;
      delete t1.worktree.mergeCommit;
    });
    assert.equal((await ctl(["done", ...base, "--agent", "w1", "--task", "1", "--summary", "merged"])).code, 0);
    assert.equal((await ctl(["claim", ...base, "--agent", "w2", "--task", "2"])).code, 0);
    assert.equal(fs.readFileSync(path.join(taskWorktreeDir(dir, 2), "src/app.js"), "utf8"), "export const x = 2;\n");
    void branch;
  }

  // -------------------------------------------------------------------------
  // 12. WORKTREE_EMPTY_MAIN_DIRTY: worker accidentally edits main repo instead of WorktreePath
  // -------------------------------------------------------------------------
  {
    const { dir } = initTempGitRepo("repo-wrong-cwd", {
      "src/oops.py": "v = 1\n",
      "src/unlocked_oops.py": "u = 1\n",
    });
    const base = ["--project", dir, "--swarm", "wrong-cwd"];
    assert.equal((await ctl(["join", ...base, "--agent", "mgr", "--role", "manager", "--goal", "Wrong cwd guard"])).code, 0);
    assert.equal(
      (
        await ctl(
          ["create", ...base, "--agent", "mgr"],
          JSON.stringify([
            { title: "Locked accidental main edit" },
            { title: "Unlocked accidental main edit" },
          ]),
        )
      ).code,
      0,
    );

    assert.equal((await ctl(["claim", ...base, "--agent", "w1", "--task", "1"])).code, 0);
    assert.equal((await ctl(["lock", ...base, "--agent", "w1", "--task", "1", "src/oops.py"])).code, 0);
    const wt1 = taskWorktreeDir(dir, 1);
    fs.writeFileSync(path.join(dir, "src/oops.py"), "v = 999\n");

    const badDone1 = await ctl(["done", ...base, "--agent", "w1", "--task", "1", "--summary", "oops edited main"]);
    assert.equal(badDone1.code, 1, "must refuse NO_CHANGES when locked file is dirty in main");
    assert.match(badDone1.out, /WORKTREE_EMPTY_MAIN_DIRTY/);
    assert.equal(fs.existsSync(wt1), true, "worktree must be preserved so worker can apply edits there");

    assert.equal((await ctl(["claim", ...base, "--agent", "w2", "--task", "2"])).code, 0);
    const wt2 = taskWorktreeDir(dir, 2);
    await new Promise((r) => setTimeout(r, 30));
    fs.writeFileSync(path.join(dir, "src/unlocked_oops.py"), "u = 888\n");
    const badDone2 = await ctl(["done", ...base, "--agent", "w2", "--task", "2", "--summary", "unlocked oops"]);
    assert.equal(badDone2.code, 1, "must refuse NO_CHANGES when recent dirty file appears in main");
    assert.match(badDone2.out, /WORKTREE_EMPTY_MAIN_DIRTY/);
    assert.equal(fs.existsSync(wt2), true);
  }

  // -------------------------------------------------------------------------
  // 13. Supervisor wave_relay skips upstream-blocked tasks & emits warning card without wasting worker launches
  // -------------------------------------------------------------------------
  {
    const { dir } = initTempGitRepo("repo-supervisor-upstream-pause", {
      "src/feature.py": "val = 0\n",
    });
    const base = ["--project", dir, "--swarm", "sup-up-gate"];
    assert.equal((await ctl(["join", ...base, "--agent", "mgr", "--role", "manager", "--goal", "Supervisor upstream"])).code, 0);
    assert.equal(
      (
        await ctl(
          ["create", ...base, "--agent", "mgr"],
          JSON.stringify([
            { title: "Shared prep", isolation: "shared" },
            { title: "Downstream worktree", depends_on: ["$1"] },
          ]),
        )
      ).code,
      0,
    );
    assert.equal((await ctl(["claim", ...base, "--agent", "w1", "--task", "1"])).code, 0);
    await new Promise((r) => setTimeout(r, 30));
    fs.writeFileSync(path.join(dir, "src/feature.py"), "val = 123\n");
    assert.equal((await ctl(["done", ...base, "--agent", "w1", "--task", "1", "--summary", "shared dirty"])).code, 0);

    const store = await openBoard("sup-up-gate", dir);
    const state = await store.view();
    const caseStore = new SupervisorCaseStore(path.join(tmp, ".sup-up-case"));
    let launchCount = 0;
    const fakeCtx = {
      config: { maxBoardAgeHours: 6, maxPerBoardWorkers: 4, maxGlobalWorkers: 8, maxRespawnsPerBoard: 16, respawnCooldownSec: 0 },
      store: caseStore,
      ignoreTempProjects: false,
      isBoardManaged: () => true,
      isLaunchBusyFn: () => false,
      setLaunchBusyFn: () => {},
      launchFn: async () => {
        launchCount++;
        return { ok: true, results: [{ conversationId: "c-new" }] };
      },
    };

    await runWaveRelayPhase(fakeCtx, {
      loadedBoards: [{ store, state }],
      sidebarEntries: [],
      perBoardActive: {},
      perBoardPending: {},
      nowMs: Date.now(),
      force: true,
      canLaunchForeground: true,
      globalActive: 0,
      maxUiActionsRemaining: 2,
    });
    assert.equal(launchCount, 0, "Supervisor MUST NOT spawn downstream worker while upstream #1 is uncommitted in main");
    const cardsBefore = caseStore.readCards();
    assert.ok(cardsBefore.some((c) => String(c.dedupKey || "").startsWith("upstream_unmerged:") && c.summary.includes("feature.py")));

    git(dir, "add", "src/feature.py");
    git(dir, "commit", "-qm", "commit feature.py");
    await runWaveRelayPhase(fakeCtx, {
      loadedBoards: [{ store, state: await store.view() }],
      sidebarEntries: [],
      perBoardActive: {},
      perBoardPending: {},
      nowMs: Date.now(),
      force: true,
      canLaunchForeground: true,
      globalActive: 0,
      maxUiActionsRemaining: 2,
    });
    assert.equal(launchCount, 1, "Supervisor launches downstream worker once main commits upstream changes");
    assert.equal(caseStore.readCards().some((c) => String(c.dedupKey || "").startsWith("upstream_unmerged:")), false);
  }

  // -------------------------------------------------------------------------
  // 14. Reused handover worktree auto fast-forwards to latest HEAD when 0 commits ahead
  // -------------------------------------------------------------------------
  {
    const { dir } = initTempGitRepo("repo-handover-ff-head", {
      "src/shared.py": "v = 1\n",
      "src/wip_only.py": "w = 0\n",
    });
    const base = ["--project", dir, "--swarm", "handover-ff"];
    assert.equal((await ctl(["join", ...base, "--agent", "mgr", "--role", "manager", "--goal", "Handover ff"])).code, 0);
    assert.equal(
      (
        await ctl(
          ["create", ...base, "--agent", "mgr"],
          JSON.stringify([
            { title: "Handover 0 commits behind HEAD" },
            { title: "Handover with WIP commits" },
            { title: "Dirty 0-commit stale wt" },
          ]),
        )
      ).code,
      0,
    );

    assert.equal((await ctl(["claim", ...base, "--agent", "w1", "--task", "1"])).code, 0);
    const wt1 = taskWorktreeDir(dir, 1);
    const oldHead = git(dir, "rev-parse", "HEAD").trim();
    assert.equal(git(wt1, "rev-parse", "HEAD").trim(), oldHead);
    assert.equal((await ctl(["done", ...base, "--agent", "w1", "--task", "1", "--status", "todo", "--summary", "requeued clean"])).code, 0);
    assert.equal(fs.existsSync(wt1), true, "clean handover must keep wt1 mounted on disk");

    assert.equal((await ctl(["claim", ...base, "--agent", "w2", "--task", "2"])).code, 0);
    const wt2 = taskWorktreeDir(dir, 2);
    fs.writeFileSync(path.join(wt2, "src/wip_only.py"), "w = 42\n");
    assert.equal((await ctl(["done", ...base, "--agent", "w2", "--task", "2", "--status", "todo", "--summary", "wip saved"])).code, 0);

    const wt3 = taskWorktreeDir(dir, 3);
    const br3 = taskBranchName("handover-ff", 3);
    git(dir, "worktree", "add", "-b", br3, wt3, oldHead);
    fs.writeFileSync(path.join(wt3, "src/shared.py"), "v = dirty_uncommitted\n");

    fs.writeFileSync(path.join(dir, "src/shared.py"), "v = 2  # landed in main\n");
    git(dir, "add", "src/shared.py");
    git(dir, "commit", "-qm", "advance main HEAD with src/shared.py");
    const newHead = git(dir, "rev-parse", "HEAD").trim();
    assert.notEqual(newHead, oldHead);

    const cl1b = await ctl(["claim", ...base, "--agent", "w1b", "--task", "1"]);
    assert.equal(cl1b.code, 0, `re-claim clean handover must succeed and ff to newHead: ${cl1b.out}`);
    assert.equal(git(wt1, "rev-parse", "HEAD").trim(), newHead, "reused clean wt1 must advance to latest main HEAD");
    assert.match(fs.readFileSync(path.join(wt1, "src/shared.py"), "utf8"), /v = 2\s+# landed in main/);
    const store = await openBoard("handover-ff", dir);
    const t1AfterFf = (await store.view()).tasks.find((t) => t.id === 1);
    assert.equal(t1AfterFf.baseCommit, newHead);
    assert.equal(t1AfterFf.worktree.baseCommit, newHead);

    fs.writeFileSync(path.join(wt1, "src/from_t1.py"), "ok = True\n");
    assert.equal((await ctl(["done", ...base, "--agent", "w1b", "--task", "1", "--summary", "done after ff"])).code, 0);

    const cl2b = await ctl(["claim", ...base, "--agent", "w2b", "--task", "2"]);
    assert.equal(cl2b.code, 0);
    assert.equal(fs.readFileSync(path.join(wt2, "src/wip_only.py"), "utf8"), "w = 42\n");
    assert.equal((await ctl(["done", ...base, "--agent", "w2b", "--task", "2", "--summary", "done wip"])).code, 0);

    const cl3Fail = await ctl(["claim", ...base, "--agent", "w3", "--task", "3"]);
    assert.equal(cl3Fail.code, 1, "must fail closed when 0-commit stale wt has conflicting dirty edit");
    assert.match(cl3Fail.out, /SWARM_WORKTREE_ERROR/);
    assert.match(cl3Fail.out, /fast-forward failed/);
    assert.match(fs.readFileSync(path.join(wt3, "src/shared.py"), "utf8"), /dirty_uncommitted/, "dirty edit in wt3 must never be wiped");
    const t3After = (await store.view()).tasks.find((t) => t.id === 3);
    assert.equal(t3After.status, "todo", "failed prepareTaskWorktree must roll task #3 cleanly back to todo");
    assert.equal(t3After.assignee, null, "failed prepareTaskWorktree must clear assignee");
  }

  // -------------------------------------------------------------------------
  // 14. Regression: WIP handover / blocked checkpoint bypasses failing pre-commit
  //     hooks (--no-verify), --takeover commits WIP properly, and untracked
  //     .serena/.pnpm-store/.tmp caches are excluded from worktree merges!
  // -------------------------------------------------------------------------
  {
    const { dir } = initTempGitRepo("repo-hook-takeover", {
      "src/app.js": "export const v = 1;\n",
    });
    // Install a strict pre-commit hook that rejects commits unless ALLOW_HOOK_PASS=1
    const hookPath = path.join(dir, ".git", "hooks", "pre-commit");
    fs.writeFileSync(hookPath, "#!/bin/sh\n[ \"$ALLOW_HOOK_PASS\" = \"1\" ] && exit 0\necho 'hook rejected' >&2\nexit 1\n", { mode: 0o755 });

    const base = ["--project", dir, "--swarm", "hook-takeover"];
    assert.equal((await ctl(["join", ...base, "--agent", "mgr", "--role", "manager", "--goal", "Hook & takeover WIP"])).code, 0);
    assert.equal((await ctl(["create", ...base, "--agent", "mgr", "--title", "WIP blocked takeover"])).code, 0);

    assert.equal((await ctl(["claim", ...base, "--agent", "w1", "--task", "1"])).code, 0);
    const wt1 = taskWorktreeDir(dir, 1);
    fs.writeFileSync(path.join(wt1, "src/app.js"), "export const v = 2;\n");
    // Drop untracked tool cache inside worktree -> must be excluded by .git/info/exclude!
    fs.mkdirSync(path.join(wt1, ".serena"), { recursive: true });
    fs.writeFileSync(path.join(wt1, ".serena/project.yml"), "local_cache: true\n");

    // Marking blocked MUST checkpoint WIP even when pre-commit hook fails!
    const blkRes = await ctl(["done", ...base, "--agent", "w1", "--task", "1", "--status", "blocked", "--summary", "upstream broken"]);
    assert.equal(blkRes.code, 0, `blocked checkpoint must succeed despite strict pre-commit hook: ${blkRes.out}`);
    const stAfterBlk = JSON.parse((await ctl(["status", ...base, "--json"])).out);
    const t1Blk = stAfterBlk.tasks.find((t) => t.id === 1);
    assert.equal(t1Blk.status, "blocked");
    assert.ok(t1Blk.handover?.commitSha, "blocked status must record WIP commitSha");

    // Verify .serena/project.yml was NOT committed into the branch!
    const committedFiles = git(wt1, "show", "--name-only", "--pretty=format:", t1Blk.handover.commitSha);
    assert.doesNotMatch(committedFiles, /\.serena/, "untracked .serena cache must never be committed by worktree checkpoint");
    assert.match(committedFiles, /src\/app\.js/);

    // Edit another file while blocked and verify --takeover ALSO commits WIP via object args!
    fs.writeFileSync(path.join(wt1, "src/extra.js"), "export const x = 3;\n");
    const takeRes = await ctl(["claim", ...base, "--agent", "w2", "--task", "1", "--takeover", "--json"]);
    assert.equal(takeRes.code, 0, `takeover must succeed and commit extra WIP: ${takeRes.out}`);
    const jTake = JSON.parse(takeRes.out);
    assert.equal(jTake.task.assignee, "w2");
    assert.equal(git(wt1, "status", "--porcelain").trim(), "", "takeover must have cleanly checkpointed dirty WIP");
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
