// Unit & CLI E2E tests for Scenario A host-side desktop worker launcher (zero live UI clicks).

import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import {
  DEFAULT_LAUNCHER_BIN,
  HARD_MAX_WORKERS,
  buildManagerCloseoutPrompt,
  buildManagerPrompt,
  buildWorkerLaunchPrompt,
  detectRunningGeminiInstances,
  formatLaunchOutcome,
  launchDesktopWorkers,
  probeDesktopLauncher,
  resolveTargetGeminiSpec,
} from "../src/launcher.js";
import {
  RESERVATION_TTL_MS,
  parseLaunchCliArgs,
  pickNextWorkerNames,
  readRecentReservations,
  recordRecentReservations,
  resolveTargetSwarm,
  runLaunchCli,
} from "../src/launch_cli.js";
import { openBoard } from "../src/store.js";

const entry = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "src", "index.js");

// 1. Prompt generation invariants
{
  const p = buildWorkerLaunchPrompt({
    name: "Worker 1",
    role: "worker",
    project: "/tmp/demo-repo",
    swarm: "feature-x",
    focus: "Implement parser module",
  });
  assert.match(p, /name="worker-1"/);
  assert.match(p, /role="worker"/);
  assert.match(p, /project="\/tmp\/demo-repo"/);
  assert.match(p, /swarm="feature-x"/);
  assert.match(p, /agent="worker-1"/);
  assert.match(p, /Implement parser module/);

  const rp = buildWorkerLaunchPrompt({ name: "rev-1", role: "reviewer", project: "/tmp/demo-repo" });
  assert.match(rp, /role="reviewer"/);
  assert.match(rp, /task_list\(status="review"\)/);
  assert.match(rp, /swarm="default"/);
  assert.match(rp, /Pass agent="rev-1", swarm="default", project="\/tmp\/demo-repo"/);
}

// 2. Hard worker cap (1..15), duplicate name, and invalid role checks
{
  assert.equal(HARD_MAX_WORKERS, 15);
  await assert.rejects(() => launchDesktopWorkers({ workers: [] }), /Provide 1 to 15 workers/);
  await assert.rejects(
    () =>
      launchDesktopWorkers({
        workers: Array.from({ length: 16 }, (_, i) => ({ name: `w${i + 1}` })),
      }),
    /at most 15 workers/,
  );
  await assert.rejects(
    () => launchDesktopWorkers({ workers: [{ name: "Worker 1" }, { name: "worker-1" }] }),
    /Duplicate worker name "worker-1"/,
  );
  await assert.rejects(
    () => launchDesktopWorkers({ workers: [{ name: "boss", role: "manager" }] }),
    /Only "worker" or "reviewer"/,
  );
}

// 3. Unsupported platform & mocked SANDBOX_BLOCKED / ACCESSIBILITY_NOT_GRANTED / OK outcomes
{
  const linux = await launchDesktopWorkers({ workers: [{ name: "worker-1" }], project: "/tmp/demo", platform: "linux" });
  assert.equal(linux.ok, false);
  assert.equal(linux.code, "UNSUPPORTED_PLATFORM");
  assert.match(formatLaunchOutcome(linux), /Fallback copy-ready prompts/);

  const sandboxed = await launchDesktopWorkers({
    workers: [{ name: "worker-1" }],
    project: "/tmp/demo",
    platform: "darwin",
    runBinary: async () => ({
      exitCode: 1,
      stdout: JSON.stringify({
        ok: false,
        code: "SANDBOX_BLOCKED",
        message: "Inside Seatbelt sandbox",
        accessibilityTrusted: false,
        geminiRunning: true,
        returnedToPreviousChat: false,
        results: [],
      }),
      stderr: "",
    }),
  });
  assert.equal(sandboxed.ok, false);
  assert.equal(sandboxed.code, "SANDBOX_BLOCKED");
  assert.match(sandboxed.remediation, /Seatbelt sandbox/);
  assert.match(sandboxed.remediation, /swarm-launch/);

  let capturedPayload = null;
  const ok = await launchDesktopWorkers({
    workers: [{ name: "worker-1" }, { name: "worker-2" }, { name: "worker-3" }],
    project: "/tmp/demo-app",
    swarm: "s1",
    autoSend: true,
    platform: "darwin",
    runBinary: async (_bin, args, stdin) => {
      assert.deepEqual(args, ["--launch"]);
      capturedPayload = JSON.parse(stdin);
      return {
        exitCode: 0,
        stdout: JSON.stringify({
          ok: true,
          code: "OK",
          message: "Launched 3 local Gemini worker chat(s) in Task Mode.",
          accessibilityTrusted: true,
          geminiRunning: true,
          returnedToPreviousChat: true,
          results: [
            { name: "worker-1", status: "launched", taskModeConfirmed: true, connectedFolderDetected: true, pasted: true, submitted: true, note: null },
            { name: "worker-2", status: "launched", taskModeConfirmed: true, connectedFolderDetected: true, pasted: true, submitted: true, note: null },
            { name: "worker-3", status: "launched", taskModeConfirmed: true, connectedFolderDetected: true, pasted: true, submitted: true, note: null },
          ],
        }),
        stderr: "",
      };
    },
  });
  assert.equal(ok.ok, true);
  assert.equal(capturedPayload.workers.length, 3);
  assert.equal(capturedPayload.projectBasename, "demo-app");
  assert.doesNotMatch(formatLaunchOutcome(ok), /Fallback copy-ready prompts/);
}

// 4. Compiled native macOS binary contract tests (read-only --probe, sandbox detection, 5-worker dryRun, >5 hard cap)
if (process.platform === "darwin" && fs.existsSync(DEFAULT_LAUNCHER_BIN)) {
  const probe = await probeDesktopLauncher();
  assert.equal(typeof probe.accessibilityTrusted, "boolean");
  assert.equal(typeof probe.geminiRunning, "boolean");
  assert.equal((probe.connectedFolders || []).includes("文件夹"), false, "placeholder folder button must not be reported as connected folder");

  const sb = spawnSync(
    "/usr/bin/sandbox-exec",
    [
      "-p",
      "(version 1)(deny default)(allow sysctl-read)(allow process-fork)(allow process-exec*)(allow file-read*)(allow file-map-executable)",
      DEFAULT_LAUNCHER_BIN,
      "--probe",
    ],
    { encoding: "utf8" },
  );
  assert.equal(sb.status, 0);
  const sbJson = JSON.parse(sb.stdout.trim());
  assert.equal(sbJson.ok, false);
  assert.equal(sbJson.code, "SANDBOX_BLOCKED");

  const dry15 = spawnSync(DEFAULT_LAUNCHER_BIN, ["--launch"], {
    input: JSON.stringify({
      workers: Array.from({ length: 15 }, (_, i) => ({ name: `w${i + 1}`, prompt: "a" })),
      dryRun: true,
    }),
    encoding: "utf8",
  });
  assert.equal(dry15.status, 0, `dryRun 15 failed: ${dry15.stderr || dry15.stdout}`);
  const dry15Json = JSON.parse(dry15.stdout.trim());
  assert.equal(dry15Json.ok, true);
  assert.equal(dry15Json.code, "DRY_RUN_OK");
  assert.equal(dry15Json.results.length, 15);

  const tooMany = spawnSync(DEFAULT_LAUNCHER_BIN, ["--launch"], {
    input: JSON.stringify({
      workers: Array.from({ length: 16 }, (_, i) => ({ name: `w${i + 1}`, prompt: "a" })),
      dryRun: true,
    }),
    encoding: "utf8",
  });
  assert.notEqual(tooMany.status, 0);
  const tooManyJson = JSON.parse(tooMany.stdout.trim());
  assert.equal(tooManyJson.ok, false);
  assert.equal(tooManyJson.code, "INVALID_WORKER_COUNT");
}

// 5. Host CLI: 1..15 args, auto latest active board, 60s launch reservation anti-collision, TTL expiry
{
  assert.equal(parseLaunchCliArgs([]).count, 1);
  assert.equal(parseLaunchCliArgs(["3"]).count, 3);
  assert.equal(parseLaunchCliArgs(["15", "/tmp/x", "--paste-only"]).autoSend, false);
  assert.deepEqual(parseLaunchCliArgs(["--names", "Worker A,worker-b,worker-c"]).names, ["worker-a", "worker-b", "worker-c"]);
  assert.throws(() => parseLaunchCliArgs(["16"]), /between 1 and 15/);
  assert.throws(() => parseLaunchCliArgs(["0"]), /between 1 and 15/);
  assert.throws(
    () => parseLaunchCliArgs(["--names", Array.from({ length: 16 }, (_, i) => `w${i + 1}`).join(",")]),
    /At most 15/,
  );

  const nowIso = new Date().toISOString();
  const picked = pickNextWorkerNames(
    {
      agents: {
        manager: { name: "manager", role: "manager", status: "online", lastSeen: nowIso },
        "worker-1": { name: "worker-1", role: "worker", status: "online", lastSeen: nowIso },
      },
      tasks: [],
    },
    3,
    "worker",
    ["worker-2"],
  );
  assert.deepEqual(picked, ["worker-3", "worker-4", "worker-5"]);

  // Regression: pickNextWorkerNames MUST be strictly monotonic and NEVER recycle offline w1/w2 when w19 exists!
  const pickedMonotonic = pickNextWorkerNames(
    {
      swarm: "项目真源统一极速并行v34",
      agents: {
        "项目真源统一极速并行v34-w1": { name: "项目真源统一极速并行v34-w1", role: "worker", status: "offline", lastSeen: "2020-01-01T00:00:00Z" },
        "项目真源统一极速并行v34-w2": { name: "项目真源统一极速并行v34-w2", role: "worker", status: "offline", lastSeen: "2020-01-01T00:00:00Z" },
        "项目真源统一极速并行v34-w19": { name: "项目真源统一极速并行v34-w19", role: "worker", status: "offline", lastSeen: "2020-01-01T00:00:00Z" },
      },
      tasks: [],
    },
    2,
    "worker",
    [],
    "项目真源统一极速并行v34",
    { spawnedNames: ["项目真源统一极速并行v34-w19"], conversationIdByAgent: { "项目真源统一极速并行v34-w2": "c_old" } },
  );
  assert.deepEqual(
    pickedMonotonic,
    ["项目真源统一极速并行v34-w20", "项目真源统一极速并行v34-w21"],
    "batch launch must allocate w20/w21 monotonically and never recycle offline w1/w2",
  );

  const tmpProj = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-cli-proj-"));
  const tmpHome = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-cli-home-"));
  const prevHome = process.env.SWARM_MCP_HOME;
  process.env.SWARM_MCP_HOME = tmpHome;
  try {
    // Create two boards; make "feature-y" strictly newer than "default"
    const sDef = await openBoard("default", tmpProj);
    await sDef.update((st) => {
      st.goal = "Old default board";
      st.project = tmpProj;
    });
    const oldTime = new Date(Date.now() - 60_000);
    fs.utimesSync(path.join(tmpProj, ".swarm", "default.json"), oldTime, oldTime);

    const sFeat = await openBoard("feature-y", tmpProj);
    await sFeat.update((st) => {
      st.goal = "Active feature-y board";
      st.project = tmpProj;
      st.agents["worker-1"] = { name: "worker-1", role: "worker", status: "online", lastSeen: nowIso };
      st.tasks.push({ id: 1, title: "Ship feature", status: "todo" });
    });

    // Without --swarm, resolveTargetSwarm must pick newest board ("feature-y")
    const autoSwarm = resolveTargetSwarm(null, tmpProj);
    assert.equal(autoSwarm.swarm, "feature-y");
    assert.equal(autoSwarm.source, "latest_active_board");

    // Reservation cache: record 2 names, verify both are preserved & skipped on immediate second launch
    const t0 = Date.now();
    const mockRunner = async (_bin, _args, stdin) => {
      const req = JSON.parse(stdin);
      return {
        exitCode: 0,
        stdout: JSON.stringify({
          ok: true,
          code: "OK",
          message: `Launched ${req.workers.length}`,
          accessibilityTrusted: true,
          geminiRunning: true,
          returnedToPreviousChat: true,
          results: req.workers.map((w) => ({
            name: w.name,
            status: "launched",
            taskModeConfirmed: true,
            connectedFolderDetected: true,
            pasted: true,
            submitted: true,
            note: null,
          })),
        }),
        stderr: "",
      };
    };

    const out1 = [];
    const rc1 = await runLaunchCli(["2", tmpProj], {
      nowMs: t0,
      log: (s) => out1.push(s),
      errLog: () => {},
      launcherOptions: { platform: "darwin", runBinary: mockRunner },
    });
    assert.equal(rc1, 0);
    assert.match(out1.join("\n"), /Swarm board : feature-y \(latest_active_board\)/);
    // Named swarm "feature-y" uses isolated swarm-prefixed worker names so it never collides with "default"!
    assert.match(out1.join("\n"), /Launching\s*: feature-y-w1 \(worker\), feature-y-w2 \(worker\)/);
    assert.deepEqual(readRecentReservations(tmpProj, "feature-y", t0 + 5_000).sort(), ["feature-y-w1", "feature-y-w2"]);

    // Second launch 5s later (before feature-y-w1/w2 join board!) must automatically pick feature-y-w3, feature-y-w4
    const out2 = [];
    const rc2 = await runLaunchCli(["2", tmpProj], {
      nowMs: t0 + 5_000,
      log: (s) => out2.push(s),
      errLog: () => {},
      launcherOptions: { platform: "darwin", runBinary: mockRunner },
    });
    assert.equal(rc2, 0);
    assert.match(out2.join("\n"), /Recently launched \(<60s, skipped\): feature-y-w1, feature-y-w2/);
    assert.match(out2.join("\n"), /Launching\s*: feature-y-w3 \(worker\), feature-y-w4 \(worker\)/);

    // After 60s TTL, reservations expire cleanly
    assert.deepEqual(readRecentReservations(tmpProj, "feature-y", t0 + RESERVATION_TTL_MS + 10_000), []);
    recordRecentReservations(tmpProj, "feature-y", ["worker-9"], t0 + RESERVATION_TTL_MS + 10_000);
    assert.deepEqual(readRecentReservations(tmpProj, "feature-y", t0 + RESERVATION_TTL_MS + 11_000), ["worker-9"]);
  } finally {
    if (prevHome === undefined) delete process.env.SWARM_MCP_HOME;
    else process.env.SWARM_MCP_HOME = prevHome;
    fs.rmSync(tmpProj, { recursive: true, force: true });
    fs.rmSync(tmpHome, { recursive: true, force: true });
  }
}

// 6. Verify swarm_join (manager) emits exact HOST LAUNCH COMMAND with --swarm & project, while worker does not
{
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-mcp-clean-"));
  const proj = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-mcp-proj-"));
  const client = new Client({ name: "verify-clean", version: "1.0.0" });
  try {
    await client.connect(
      new StdioClientTransport({
        command: process.execPath,
        args: [entry],
        env: { ...process.env, SWARM_MCP_HOME: home, SWARM_NO_UPDATE_CHECK: "1", SWARM_NO_DASHBOARD: "1" },
      }),
    );
    const names = (await client.listTools()).tools.map((t) => t.name);
    assert.equal(names.includes("swarm_launch_workers"), false);
    assert.equal(names.length, 18);
    assert.match(client.getInstructions() || "", /HOST LAUNCH COMMAND/);

    const mgrRes = await client.callTool({
      name: "swarm_join",
      arguments: { name: "mgr", role: "manager", swarm: "custom-ux", project: proj, goal: "Test launch cmd" },
    });
    const mgrText = mgrRes.content.map((c) => c.text).join("\n");
    assert.match(mgrText, /HOST LAUNCH COMMAND/);
    assert.ok(
      mgrText.includes(`swarm-launch 2 --swarm "custom-ux" "${fs.realpathSync(proj)}"`) ||
        mgrText.includes(`swarm-launch 2 --swarm "custom-ux" "${proj}"`),
      `Missing exact launch command in manager swarm_join output:\n${mgrText}`,
    );

    const wrkRes = await client.callTool({
      name: "swarm_join",
      arguments: { name: "worker-1", role: "worker", swarm: "custom-ux", project: proj },
    });
    const wrkText = wrkRes.content.map((c) => c.text).join("\n");
    assert.doesNotMatch(wrkText, /HOST LAUNCH COMMAND/);

    // Multi-Gemini detection, target resolution & payload propagation
    const detectedFromBridge = await detectRunningGeminiInstances({
      bridgeHealth: {
        ok: true,
        attached_instances: [
          { pid: 48379, bundle_id: "com.google.GeminiMacOS", bundle_path: "/Applications/Gemini.app", app_name: "Gemini.app", frontmost: false },
          { pid: 30835, bundle_id: "com.custom.gemini.second", bundle_path: "/Applications/Gemini-2.app", app_name: "Gemini-2.app", frontmost: true },
        ],
      },
    });
    assert.equal(detectedFromBridge.length, 2);
    assert.equal(detectedFromBridge[1].appName, "Gemini-2.app");

    const detectedFromPs = await detectRunningGeminiInstances({
      platform: "darwin",
      runExec: async (cmd) => {
        if (cmd === "/bin/ps") {
          return {
            ok: true,
            stdout: [
              "30835 /Applications/Gemini-2.app/Contents/MacOS/Gemini",
              "30879 /Applications/Gemini-2.app/Contents/Helpers/GeminiAppLauncher.app/Contents/MacOS/GeminiAppLauncher",
              "42614 /Applications/Gemini.app/Contents/PlugIns/FinderSyncExtension.appex/Contents/MacOS/FinderSyncExtension",
              "48379 /Applications/Gemini.app/Contents/MacOS/Gemini",
            ].join("\n"),
          };
        }
        return { ok: true, stdout: "com.custom.gemini.second\n" };
      },
    });
    assert.equal(detectedFromPs.length, 2);
    assert.deepEqual(detectedFromPs.map((x) => x.pid), [30835, 48379]);

    const resolvedExact = resolveTargetGeminiSpec(
      { pid: 30835, bundleId: "com.custom.gemini.second", bundlePath: "/Applications/Gemini-2.app" },
      detectedFromBridge,
    );
    assert.equal(resolvedExact.missing, false);
    assert.equal(resolvedExact.targetPid, 30835);
    assert.equal(resolvedExact.matchedBy, "pid");

    const resolvedRealign = resolveTargetGeminiSpec(
      { pid: 99999, bundleId: "com.custom.gemini.second", bundlePath: "/Applications/Gemini-2.app" },
      detectedFromBridge,
    );
    assert.equal(resolvedRealign.missing, false);
    assert.equal(resolvedRealign.targetPid, 30835);
    assert.equal(resolvedRealign.matchedBy, "bundle_path");

    const resolvedMissing = resolveTargetGeminiSpec(
      { pid: 30835, bundleId: "com.custom.gemini.second", bundlePath: "/Applications/Gemini-2.app" },
      [detectedFromBridge[0]],
    );
    assert.equal(resolvedMissing.missing, true);
    assert.equal(resolvedMissing.bound, true);

    assert.equal(parseLaunchCliArgs(["--target-pid", "30835", "--target-app", "Gemini-2.app"]).targetPid, 30835);
    let capturedLaunchPayload = null;
    const targetRes = await launchDesktopWorkers({
      workers: [{ name: "w-multi", role: "worker", focus: "Target check", mode: "cli" }],
      project: proj,
      swarm: "multi-gemini",
      targetPid: 30835,
      targetBundleId: "com.custom.gemini.second",
      targetAppPath: "/Applications/Gemini-2.app",
      platform: "darwin",
      runBinary: async (_bin, _args, stdin) => {
        capturedLaunchPayload = JSON.parse(stdin);
        return {
          exitCode: 0,
          stdout: JSON.stringify({
            ok: true,
            code: "OK",
            message: "Launched",
            accessibilityTrusted: true,
            geminiRunning: true,
            geminiPid: 30835,
            geminiAppName: "Gemini-2.app",
            returnedToPreviousChat: true,
            results: [{ name: "w-multi", status: "launched", taskModeConfirmed: true, connectedFolderDetected: true, pasted: true, submitted: true }],
          }),
        };
      },
    });
    assert.equal(capturedLaunchPayload.targetPid, 30835);
    assert.equal(capturedLaunchPayload.targetAppPath, "/Applications/Gemini-2.app");
    assert.equal(targetRes.geminiPid, 30835);
    assert.equal(targetRes.geminiAppName, "Gemini-2.app");

    // Verify AX Bridge {"ok":false,"error":"target_app_not_attached"} surfaces error code/message/remediation cleanly (not blank "FAILED")
    const errRes = await launchDesktopWorkers({
      workers: [{ name: "w-err", role: "worker", focus: "Err check", mode: "cli" }],
      project: proj,
      swarm: "multi-gemini",
      platform: "darwin",
      runBinary: async () => ({
        exitCode: 1,
        stdout: JSON.stringify({ ok: false, error: "target_app_not_attached" }),
      }),
    });
    assert.equal(errRes.ok, false);
    assert.equal(errRes.code, "TARGET_APP_NOT_ATTACHED");
    assert.equal(errRes.message, "target_app_not_attached");
    assert.ok(errRes.remediation && errRes.remediation.includes("GeminiAXBridge"));

    // Verify Line-1 【T<NN>】 task badge for Gemini App sidebar auto-naming + One-Window-One-Task Iron Law + --takeover docs
    const titledPrompt = buildWorkerLaunchPrompt({
      name: "riffa-v03-w10",
      role: "worker",
      project: "/Volumes/SSD/Projects/Riffa",
      swarm: "riffa_v03",
      mode: "cli",
      taskId: 20,
      taskTitle: "[W1b][coder][T20] L2 多语出海 LanguageRippleRetimer",
    });
    const firstLine = titledPrompt.split("\n")[0];
    assert.match(firstLine, /^【T20】Riffa T20 /, "Line 1 must open with 【T20】 so Gemini App auto-title carries the task ID");
    assert.match(titledPrompt, /一窗一任务铁律/);
    assert.match(titledPrompt, /--takeover/);
    assert.doesNotMatch(titledPrompt, /允许顺手再认领/, "must never invite worker to claim a 2nd task");

    // Cross-platform Windows prompt generation: must use PATH commands (`swarmctl`/`gbatch`), never `/opt/homebrew/bin/`
    const winWorkerPrompt = buildWorkerLaunchPrompt({
      name: "win-w1",
      role: "worker",
      project: "C:\\Users\\dev\\my-app",
      swarm: "win_test",
      mode: "cli",
      taskId: 3,
      taskTitle: "[T03] Win port",
      platform: "win32",
    });
    assert.doesNotMatch(winWorkerPrompt, /\/opt\/homebrew\/bin\//);
    assert.match(winWorkerPrompt, /`swarmctl claim/);
    assert.match(winWorkerPrompt, /`gbatch`/);
    assert.match(winWorkerPrompt, /^【T03】my-app T03 /);

    const winMgrPrompt = buildManagerPrompt({ project: "C:\\Users\\dev\\my-app", swarm: "win_test", platform: "win32" });
    assert.doesNotMatch(winMgrPrompt, /\/opt\/homebrew\/bin\//);
    assert.match(winMgrPrompt, /swarmctl join/);

    const winCloseoutPrompt = buildManagerCloseoutPrompt({ project: "C:\\Users\\dev\\my-app", swarm: "win_test", platform: "win32" });
    assert.doesNotMatch(winCloseoutPrompt, /\/opt\/homebrew\/bin\//);
    assert.match(winCloseoutPrompt, /`swarmctl finish/);

    console.log("launcher & host CLI tests passed");
  } finally {
    await client.close();
    fs.rmSync(home, { recursive: true, force: true });
    fs.rmSync(proj, { recursive: true, force: true });
  }
}
