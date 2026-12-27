// Constants and safety guard token lists for Swarm AI Supervisor.

import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

export const DEFAULT_BRIDGE_URL = "http://127.0.0.1:56433";

export function resolveDefaultAxConfigPath(candidatesOverride = null) {
  const candidates = Array.isArray(candidatesOverride) && candidatesOverride.length
    ? candidatesOverride
    : [
        path.join(os.homedir(), ".swarm-mcp", "ax-bridge-config.json"),
        path.join(os.homedir(), "Projects", "MacAXAutoClicker", "config.json"),
        path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..", "..", "ax-bridge", "config.json"),
        path.join(os.homedir(), "Projects", "gemini-forge", "packages", "ax-bridge", "config.json"),
      ];
  let firstExisting = null;
  for (const c of candidates) {
    if (!fs.existsSync(c)) continue;
    if (!firstExisting) firstExisting = c;
    try {
      const parsed = JSON.parse(fs.readFileSync(c, "utf8"));
      const sar = parsed?.swarm_auto_resume || {};
      if (String(sar.llm_api_key || "").trim()) return c;
    } catch {
      // ignore malformed candidate and keep scanning
    }
  }
  return firstExisting || candidates[0];
}

export const DEFAULT_AX_CONFIG_PATH = resolveDefaultAxConfigPath();
export const MAX_CASE_BYTES = 2500;
export const MAX_REPLY_LEN = 500;
export const MAX_CALLBACK_RECOVERIES_PER_TASK = 6;
export const MAX_CONSECUTIVE_DEFERS_PER_TASK = 3;

export const DANGEROUS_REPLY_TOKENS = [
  "rm -rf",
  "rm -fr",
  "git reset --hard",
  "git push --force",
  "git push -f",
  "git clean -f",
  "git clean -fd",
  "git checkout --",
  "git restore ",
  "git stash",
  "sudo ",
  "mkfs",
  "dd if=",
  "shutdown",
  "reboot",
  "killall ",
];
