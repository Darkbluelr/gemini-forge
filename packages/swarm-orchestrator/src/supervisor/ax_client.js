// Local AX Bridge HTTP Client (reads ~/.swarm-mcp/ax-bridge.token dynamically)

import fs from "node:fs";
import path from "node:path";
import { swarmHome } from "../store.js";
import { DEFAULT_BRIDGE_URL } from "./constants.js";

export class AxBridgeClient {
  constructor({ baseUrl = DEFAULT_BRIDGE_URL, tokenPath = path.join(swarmHome(), "ax-bridge.token"), fetchFn = fetch } = {}) {
    this.baseUrl = String(baseUrl || DEFAULT_BRIDGE_URL).replace(/\/+$/, "");
    this.tokenPath = tokenPath;
    this.fetchFn = fetchFn;
  }

  readToken() {
    try {
      return fs.readFileSync(this.tokenPath, "utf8").trim();
    } catch {
      return "";
    }
  }

  async request(method, pathname, body = null, { auth = true, timeoutMs = 12_000, _retried401 = false } = {}) {
    const headers = {};
    if (auth) {
      const tok = this.readToken();
      if (!tok) return { ok: false, status: 0, error: "bridge_token_missing" };
      headers.authorization = `Bearer ${tok}`;
    }
    let payload;
    if (body !== null && method !== "GET") {
      headers["content-type"] = "application/json";
      payload = JSON.stringify(body);
    }
    try {
      const res = await this.fetchFn(`${this.baseUrl}${pathname}`, {
        method,
        headers,
        body: payload,
        signal: AbortSignal.timeout(timeoutMs),
      });
      if (auth && res.status === 401 && !_retried401) {
        const refreshed = this.readToken();
        if (refreshed) {
          return this.request(method, pathname, body, { auth, timeoutMs, _retried401: true });
        }
      }
      const json = await res.json().catch(() => ({ ok: false, error: `http_${res.status}` }));
      return { ...json, status: res.status };
    } catch (err) {
      return { ok: false, status: 0, error: err?.name === "TimeoutError" ? "bridge_timeout" : err?.message || "bridge_unreachable" };
    }
  }

  health() {
    return this.request("GET", "/health", null, { auth: false, timeoutMs: 2500 });
  }

  listSidebar({ allowScroll = false, targetPid = null } = {}) {
    const params = new URLSearchParams();
    if (allowScroll) params.set("allow_scroll", "1");
    if (Number.isInteger(Number(targetPid)) && Number(targetPid) > 0) params.set("pid", String(Number(targetPid)));
    const q = params.size ? `?${params.toString()}` : "";
    return this.request("GET", `/sidebar${q}`, null, { auth: true, timeoutMs: 18_000 });
  }

  inspectChat({ conversationId, title, force = false, returnToPrevious = true, allowScroll = true, targetPid = null }) {
    const pid = Number.isInteger(Number(targetPid)) && Number(targetPid) > 0 ? Number(targetPid) : null;
    return this.request(
      "POST",
      "/inspect-chat",
      {
        conversation_id: conversationId || "",
        title: title || "",
        force: Boolean(force),
        return_to_previous: Boolean(returnToPrevious),
        allow_scroll: Boolean(allowScroll),
        ...(pid ? { target_pid: pid } : {}),
      },
      { auth: true, timeoutMs: 18_000 },
    );
  }

  sendReply({ conversationId, title, text, force = false, returnToPrevious = true, dryRun = false, targetPid = null }) {
    const pid = Number.isInteger(Number(targetPid)) && Number(targetPid) > 0 ? Number(targetPid) : null;
    return this.request(
      "POST",
      "/send-reply",
      {
        conversation_id: conversationId || "",
        title: title || "",
        text: String(text || ""),
        force: Boolean(force),
        return_to_previous: Boolean(returnToPrevious),
        dry_run: Boolean(dryRun),
        ...(pid ? { target_pid: pid } : {}),
      },
      { auth: true, timeoutMs: 20_000 },
    );
  }

  clearBlueDot({ conversationId, title, force = false, returnToPrevious = true, targetPid = null }) {
    const pid = Number.isInteger(Number(targetPid)) && Number(targetPid) > 0 ? Number(targetPid) : null;
    return this.request(
      "POST",
      "/clear-blue-dot",
      {
        conversation_id: conversationId || "",
        title: title || "",
        force: Boolean(force),
        return_to_previous: Boolean(returnToPrevious),
        ...(pid ? { target_pid: pid } : {}),
      },
      { auth: true, timeoutMs: 12_000 },
    );
  }
}
