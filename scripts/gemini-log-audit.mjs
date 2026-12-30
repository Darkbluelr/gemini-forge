#!/usr/bin/env node
// Gemini Desktop App 原生诊断日志深度体检器（零依赖 Node.js >= 18）
// 用法:
//   node scripts/gemini-log-audit.mjs                    # 分析全部当日 diagnostic*.log
//   node scripts/gemini-log-audit.mjs --minutes 60       # 仅分析最近 60 分钟
//   node scripts/gemini-log-audit.mjs --dir /path/to/Logs

import fs from "node:fs";
import os from "node:os";
import path from "node:path";

function resolveDefaultLogDir() {
  if (process.platform === "win32") {
    const localApp = process.env.LOCALAPPDATA || path.join(os.homedir(), "AppData", "Local");
    const roamingApp = process.env.APPDATA || path.join(os.homedir(), "AppData", "Roaming");
    const candidates = [
      path.join(localApp, "Google", "Gemini", "Logs"),
      path.join(localApp, "Gemini", "Logs"),
      path.join(localApp, "Google", "GeminiDesktop", "Logs"),
      path.join(roamingApp, "Google", "Gemini", "Logs"),
    ];
    for (const c of candidates) {
      if (fs.existsSync(c)) return c;
    }
    return candidates[0];
  }
  return path.join(os.homedir(), "Library", "Caches", "com.google.GeminiMacOS", "Logs");
}

const args = process.argv.slice(2);
let logDir = resolveDefaultLogDir();
let minutes = 0;

for (let i = 0; i < args.length; i++) {
  if (args[i] === "--dir" && args[i + 1]) logDir = args[++i];
  else if (args[i] === "--minutes" && args[i + 1]) minutes = Number(args[++i]) || 0;
  else if (args[i] === "-h" || args[i] === "--help") {
    console.log("Usage: node scripts/gemini-log-audit.mjs [--minutes N] [--dir <logDir>]");
    process.exit(0);
  }
}

if (!fs.existsSync(logDir)) {
  console.error(`❌ 未找到 Gemini Desktop App 日志目录: ${logDir}`);
  if (process.platform === "win32") {
    console.error("💡 Windows 端可通过 --dir <实际日志目录> 手动指定（可先运行 windows\\probe-gemini-uia.ps1 探测日志路径）。");
  }
  process.exit(1);
}

const files = fs
  .readdirSync(logDir)
  .filter((f) => f.startsWith("diagnostic") && f.endsWith(".log"))
  .sort();

if (!files.length) {
  console.error(`❌ 目录下没有 diagnostic*.log 文件: ${logDir}`);
  process.exit(1);
}

let cutoffStr = "";
if (minutes > 0) {
  const d = new Date(Date.now() - minutes * 60_000);
  const pad = (n) => String(n).padStart(2, "0");
  cutoffStr =
    `${d.getFullYear()}${pad(d.getMonth() + 1)}${pad(d.getDate())}-` +
    `${pad(d.getHours())}${pad(d.getMinutes())}${pad(d.getSeconds())}`;
}

const lineRe = /^(\d{8}-\d{6}\.\d{3}) \[[^\]]*\] \[([^\s\]]+) [^\]]*\] (.*)$/;

const tools = {};
let totalTools = 0;
let bgCount = 0;
let totalLines = 0;
let totalBytes = 0;
let firstTs = null;
let lastTs = null;
let firstLaunchMs = null;
let lastLaunchMs = null;

const timeoutsByTool = {};
const uploadSummary = { success: 0, failNetwork: 0, failAccess: 0, byType: {} };
let cookieFail = 0;
let cookieOk = 0;
let regDevFail = 0;
let streamErr14 = 0;
let streamErr9 = 0;
let streamErrOther = 0;
let rolloverCount = 0;
const footprints = [];
const rpcLatencies = [];
const gccBursts = [];
let curGcc = null;
const asyncDone = { completed: 0, aborted: 0, timedOut: 0 };

for (const f of files) {
  const full = path.join(logDir, f);
  totalBytes += fs.statSync(full).size;
  const lines = fs.readFileSync(full, "utf8").split("\n");
  for (const l of lines) {
    if (!l) continue;
    const m = lineRe.exec(l);
    if (!m) continue;
    const [, ts, swift, msg] = m;
    if (cutoffStr && ts.slice(0, 15) < cutoffStr) continue;

    totalLines++;
    if (!firstTs) firstTs = ts;
    lastTs = ts;

    const sl = /sinceLaunchMs=NoPII<String>\(value: "([\d.]+)"\)/.exec(msg);
    if (sl) {
      const v = Number(sl[1]);
      if (firstLaunchMs === null) firstLaunchMs = v;
      lastLaunchMs = v;
    }

    const lat = /latencyMs=NoPII<String>\(value: "([\d.]+)"\)/.exec(msg);
    if (lat) {
      const v = Number(lat[1]);
      if (Number.isFinite(v)) rpcLatencies.push(v);
    }

    const tm = /\[ClientTools\] Executing function call \(\d+\/\d+\): (\S+)/.exec(msg);
    if (tm) {
      totalTools++;
      tools[tm[1]] = (tools[tm[1]] || 0) + 1;
    }

    if (msg.includes("Sandboxed command backgrounded")) bgCount++;

    const to = /Tool call timed out on client: (\S+)/.exec(msg);
    if (to) timeoutsByTool[to[1]] = (timeoutsByTool[to[1]] || 0) + 1;

    if (msg.includes("[AttachmentUpload]")) {
      const ty = /type=(\S+)/.exec(msg)?.[1] || "?";
      uploadSummary.byType[ty] = (uploadSummary.byType[ty] || 0) + 1;
      if (msg.includes("result=SUCCESS")) uploadSummary.success++;
      else if (msg.includes("reason=NETWORK")) uploadSummary.failNetwork++;
      else uploadSummary.failAccess++;
    }

    if (msg.includes("Cookie bootstrap failed") || msg.includes("Failed to exchange cookies")) cookieFail++;
    if (swift === "WebSessionServiceImpl.swift" && !msg.includes("failed")) cookieOk++;
    if (msg.includes("RegisterDevice failed")) regDevFail++;

    if (msg.includes("Loop exited with ERROR")) {
      if (msg.includes("code=14")) streamErr14++;
      else if (msg.includes("code=9")) streamErr9++;
      else streamErrOther++;
    }
    if (msg.includes("Proactive rollover watchdog fired")) rolloverCount++;

    if (msg.includes("Async response completed")) {
      if (msg.includes("isAborted=true")) asyncDone.aborted++;
      else if (msg.includes("isPollingTimedOut=true")) asyncDone.timedOut++;
      else asyncDone.completed++;
    }

    const fpM = /Footprint=(\d+) limit=\d+ isHighMemoryPressure=(\S+)/.exec(msg);
    if (fpM) footprints.push({ mb: Number(fpM[1]) / 1048576, high: fpM[2] === "true" });

    if (msg.includes("GetCustomizationCatalog")) {
      const sec = Number(ts.slice(9, 11)) * 3600 + Number(ts.slice(11, 13)) * 60 + Number(ts.slice(13, 15));
      if (!curGcc || sec - curGcc.endSec > 3) {
        curGcc = { ts: ts.slice(9, 15), endSec: sec, count: 1 };
        gccBursts.push(curGcc);
      } else {
        curGcc.endSec = sec;
        curGcc.count++;
      }
    }
  }
}

const pct = (n, d) => (d > 0 ? `${((n / d) * 100).toFixed(1)}%` : "0.0%");
const median = (arr) => {
  if (!arr.length) return 0;
  const s = [...arr].sort((a, b) => a - b);
  return s[Math.floor(s.length / 2)];
};

console.log("============================================================");
console.log("  Gemini Desktop App 运行日志体检报告");
console.log("============================================================");
console.log(`日志范围 : ${firstTs || "-"} -> ${lastTs || "-"} (${files.length} 个文件, ${(totalBytes / 1048576).toFixed(1)} MB, ${totalLines} 行)`);
if (lastLaunchMs !== null) {
  console.log(`连续运行 : ${(lastLaunchMs / 3600000).toFixed(2)} 小时 (sinceLaunchMs)`);
}
console.log(`总调用数 : ${totalTools} 次工具调用 | 后台转出: ${bgCount} 次 | 主动换流(240s): ${rolloverCount} 次`);

console.log("\n[1] 工具调用分布");
for (const [k, v] of Object.entries(tools).sort((a, b) => b[1] - a[1])) {
  console.log(`  ${k.padEnd(24)} ${String(v).padStart(5)} (${pct(v, totalTools).padStart(5)})`);
}

const runCmd = tools.run_command || 0;
const syncPct = runCmd > 0 ? pct(Math.max(0, runCmd - bgCount), runCmd) : "0.0%";
console.log(`  -> run_command 10s 内同步返回率: ${syncPct}`);

console.log("\n[2] 附件上传 / Cookie / 网络健康度");
const upTotal = uploadSummary.success + uploadSummary.failNetwork + uploadSummary.failAccess;
console.log(`  附件上传   : 成功 ${uploadSummary.success} / 总计 ${upTotal} (网络失败 ${uploadSummary.failNetwork}, 权限失败 ${uploadSummary.failAccess}) 类型=${JSON.stringify(uploadSummary.byType)}`);
console.log(`  OAuth 刷新 : 失败 ${cookieFail} 次`);
console.log(`  流/设备错  : iRPC:14=${streamErr14}, iRPC:9=${streamErr9}, 其他=${streamErrOther}, RegisterDevice失败=${regDevFail}`);
console.log(`  客户端超时 : ${JSON.stringify(timeoutsByTool)}`);
console.log(`  RPC 延迟   : 中位 ${median(rpcLatencies).toFixed(0)}ms (样本 ${rpcLatencies.length})`);
console.log(`  异步轮次   : 完成=${asyncDone.completed}, 中止=${asyncDone.aborted}, 超时=${asyncDone.timedOut}`);

console.log("\n[3] 内存与上游订阅者泄漏体检");
if (footprints.length) {
  const mbs = footprints.map((x) => x.mb);
  console.log(`  内存 Footprint : ${Math.min(...mbs).toFixed(0)} ~ ${Math.max(...mbs).toFixed(0)} MB (高内存压力 ${footprints.filter((x) => x.high).length} 次)`);
}
const bigGcc = gccBursts.filter((b) => b.count >= 5);
if (bigGcc.length) {
  const peakGcc = Math.max(...bigGcc.map((b) => b.count));
  const latestGcc = bigGcc.at(-1).count;
  console.log(`  GetCustomizationCatalog 并发峰值: 最高 ${peakGcc} / 最近 ${latestGcc}（>= 50 建议空闲时 Cmd+Q 重启 Gemini App 清零）`);
}

console.log("\n[4] 诊断建议");
const tips = [];
if (totalTools > 20 && runCmd / totalTools < 0.75) {
  tips.push("- run_command 占比偏低 (<75%)：请检查是否已上传 skill/gemini-engineering.zip 并写入仓库 GEMINI.md。");
}
if (uploadSummary.failNetwork > 0 || cookieFail > 0) {
  tips.push("- 检测到 Scotty 上传或 OAuth Cookie 失败：请按 prompts/02-network-and-proxy-setup.md 排查 *.google.com 与 *.googleapis.com 分流脑裂。");
}
if ((timeoutsByTool.grep_search || 0) + (timeoutsByTool.find_by_name || 0) > 0) {
  tips.push("- 内置 grep_search / find_by_name 出现超时：请禁掉内置检索并强制走 gbatch refs / gbatch tree。");
}
if (bigGcc.length && bigGcc.at(-1).count >= 50) {
  tips.push("- GetCustomizationCatalog 订阅者已累积至 >=50：建议本批任务结束后 Cmd+Q 重启一次 Gemini App。");
}
if (!tips.length) {
  console.log("  ✅ 全部核心指标健康！");
} else {
  for (const t of tips) console.log(`  ${t}`);
}
