// End-to-end check for stateless / respawning MCP hosts (such as Gemini for Mac):
// Every tool call runs in a fresh Node stdio process. Verifies automatic session
// recovery (same client name and rotated hex suffix), pre-patch board recovery,
// explicit multi-agent `agent` parameter override, and clean logout on swarm_leave.

import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";

const entry = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "src", "index.js");
const home = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-reconnect-"));
const project = path.join(home, "swarm-demo");
fs.mkdirSync(project, { recursive: true });

const baseEnv = {
  ...process.env,
  SWARM_MCP_HOME: path.join(home, ".swarm-mcp"),
  SWARM_NO_UPDATE_CHECK: "1",
  SWARM_NO_DASHBOARD: "1",
};

async function oneShot(clientName, tool, args = {}, extraEnv = {}) {
  const client = new Client({ name: clientName, version: "1.0.0" });
  const transport = new StdioClientTransport({
    command: process.execPath,
    args: [entry],
    env: { ...baseEnv, ...extraEnv },
    cwd: project,
  });
  await client.connect(transport);
  try {
    const r = await client.callTool({ name: tool, arguments: args });
    const out = r.content.map((c) => c.text).join("\n");
    if (r.isError) throw new Error(`${clientName}.${tool}: ${out}`);
    return out;
  } finally {
    await client.close();
  }
}

try {
  // 1) Before anyone joins, a call still fails cleanly with "Not joined yet".
  await assert.rejects(oneShot("gemini-swarm-8f0962-client", "swarm_status"), /Not joined yet/);

  // 2) Process #1 joins as manager, then exits completely.
  const joined = await oneShot("gemini-swarm-8f0962-client", "swarm_join", {
    name: "gemini-manager",
    role: "manager",
    goal: "Build textstats CLI",
    project,
  });
  assert.match(joined, /Joined as "gemini-manager" \(manager\)/);

  // 3) Process #2 (fresh process, SAME client name) writes a shared note & creates tasks without re-joining.
  const noteOut = await oneShot("gemini-swarm-8f0962-client", "note_set", {
    key: "architecture",
    value: "analyzer.py + cli.py + tests",
  });
  assert.match(noteOut, /Saved note "architecture"/);

  // 4) Process #3 (fresh process, ROTATED hex suffix in client name!) creates tasks & checks status seamlessly.
  const created = await oneShot("gemini-swarm-a1b2c3-client", "task_create", {
    tasks: [
      { title: "Core analyzer", description: "Implement word/line/char stats" },
      { title: "CLI wrapper", depends_on: ["$1"] },
    ],
  });
  assert.match(created, /Created 2 task\(s\)/);
  assert.match(created, /#2 \[todo\] CLI wrapper .*deps:#1/);

  const status = await oneShot("gemini-swarm-d4e5f6-client", "swarm_status");
  assert.match(status, /gemini-manager \(you\) — manager/);
  assert.match(status, /Shared notes: architecture/);

  // 5) Unrelated client ("other-client") MUST NOT steal gemini-manager's session.
  await assert.rejects(oneShot("other-client", "swarm_status"), /Not joined yet/);

  // 6) Multi-agent explicit identity across respawns: worker joins in process #4, claims/completes in #5 & #6.
  await oneShot("gemini-worker-client", "swarm_join", {
    name: "worker-1",
    role: "worker",
    project,
  });
  const claimed = await oneShot("stateless-host", "task_claim", {
    agent: "worker-1",
    wait_seconds: 0,
  });
  assert.match(claimed, /You claimed task #1/);

  const updated = await oneShot("stateless-host", "task_update", {
    agent: "worker-1",
    task_id: 1,
    status: "done",
    result: "Implemented analyzer.py",
  });
  assert.match(updated, /Unblocked: #2/);

  // Manager explicitly checks report via `agent` override in a fresh process.
  const report = await oneShot("stateless-host", "swarm_report", { agent: "gemini-manager" });
  assert.match(report, /1 of 2 tasks done/);

  // 7) After swarm_leave, a new process must NOT resurrect the offline agent.
  const left = await oneShot("gemini-swarm-8f0962-client", "swarm_leave", { agent: "gemini-manager" });
  assert.match(left, /Left swarm "default"/);
  await assert.rejects(oneShot("gemini-swarm-8f0962-client", "swarm_status"), /Not joined yet/);
  await assert.rejects(oneShot("stateless-host", "swarm_status", { agent: "gemini-manager" }), /not joined on swarm/);

  // 8) Multi-swarm isolation: two concurrent swarms ("default" and "browser-ux") in the SAME project,
  //    BOTH having an agent named "worker-3" and sharing the exact same Gemini client name across respawns.
  await oneShot("gemini-swarm-8f0962-client", "swarm_join", {
    name: "default-mgr",
    role: "manager",
    swarm: "default",
    goal: "Mainlink tasks",
    project,
  });
  await oneShot("gemini-swarm-8f0962-client", "task_create", {
    agent: "default-mgr",
    swarm: "default",
    project,
    tasks: [{ title: "DEFAULT-ONLY-TASK", assignee: "worker-3" }],
  });
  await oneShot("gemini-swarm-8f0962-client", "swarm_join", {
    name: "worker-3",
    role: "worker",
    swarm: "default",
    project,
  });

  await oneShot("gemini-swarm-8f0962-client", "swarm_join", {
    name: "browser-mgr",
    role: "manager",
    swarm: "browser-ux",
    goal: "Browser tasks",
    project,
  });
  await oneShot("gemini-swarm-8f0962-client", "task_create", {
    agent: "browser-mgr",
    swarm: "browser-ux",
    project,
    tasks: [{ title: "BROWSER-ONLY-TASK", assignee: "worker-3" }],
  });
  await oneShot("gemini-swarm-8f0962-client", "swarm_join", {
    name: "worker-3",
    role: "worker",
    swarm: "browser-ux",
    project,
  });

  // Omitting `swarm` while "worker-3" is active in BOTH swarms MUST fail closed instead of silently teleporting!
  await assert.rejects(
    oneShot("gemini-swarm-8f0962-client", "swarm_status", { agent: "worker-3" }),
    /Ambiguous agent "worker-3": active in multiple concurrent swarms/,
  );

  // Explicit `swarm` routes each same-named worker strictly to its own board with zero cross-talk.
  const claimDefault = await oneShot("gemini-swarm-8f0962-client", "task_claim", {
    agent: "worker-3",
    swarm: "default",
    project,
    wait_seconds: 0,
  });
  assert.match(claimDefault, /DEFAULT-ONLY-TASK/);
  assert.doesNotMatch(claimDefault, /BROWSER-ONLY-TASK/);

  const claimBrowser = await oneShot("gemini-swarm-8f0962-client", "task_claim", {
    agent: "worker-3",
    swarm: "browser-ux",
    project,
    wait_seconds: 0,
  });
  assert.match(claimBrowser, /BROWSER-ONLY-TASK/);
  assert.doesNotMatch(claimBrowser, /DEFAULT-ONLY-TASK/);

  // Leaving "browser-ux" MUST NOT wipe or log out "default"'s worker-3!
  await oneShot("gemini-swarm-8f0962-client", "swarm_leave", {
    agent: "worker-3",
    swarm: "browser-ux",
    project,
  });
  const defaultStillAlive = await oneShot("gemini-swarm-8f0962-client", "swarm_status", {
    agent: "worker-3",
    swarm: "default",
    project,
  });
  assert.match(defaultStillAlive, /Swarm "default"/);
  assert.match(defaultStillAlive, /worker-3 \(you\)/);

  // Now that only "default" has worker-3 online, omitting `swarm` resolves unambiguously to "default" again.
  const unambiguous = await oneShot("gemini-swarm-8f0962-client", "swarm_status", { agent: "worker-3" });
  assert.match(unambiguous, /Swarm "default"/);

  console.log("reconnect test passed");
} finally {
  fs.rmSync(home, { recursive: true, force: true });
}
