#!/usr/bin/env bash
set -euo pipefail

# 全链路环境、服务与 Google 网络 TLS 检查脚本

PASS=0
WARN=0
FAIL=0

ok()   { echo "  [OK]   $1"; PASS=$((PASS + 1)); }
warn() { echo "  [WARN] $1"; WARN=$((WARN + 1)); }
fail() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

echo "=== 1. 基础环境 ==="
for cmd in python3 node swiftc rg ast-grep; do
  if command -v "$cmd" >/dev/null 2>&1; then
    ok "$cmd -> $(command -v "$cmd")"
  else
    if [[ "$cmd" == "rg" ]]; then
      warn "未安装 ripgrep (rg)，建议 brew install ripgrep 以获得最佳检索速度"
    elif [[ "$cmd" == "ast-grep" ]]; then
      warn "未安装 ast-grep，gbatch sym / outline 将不可用（建议 brew install ast-grep）"
    else
      fail "缺少必需命令: $cmd"
    fi
  fi
done

echo ""
echo "=== 2. 套件二进制与工具链 ==="
for bin in gbatch swarmctl swarm-dashboard; do
  if command -v "$bin" >/dev/null 2>&1; then
    ok "$bin -> $(command -v "$bin")"
  else
    fail "未在 PATH 中找到 $bin（请先运行 ./scripts/install.sh）"
  fi
done

for helper in /opt/homebrew/lib/gemini-mcp/bin/gbatch-vision /usr/local/lib/gemini-mcp/bin/gbatch-vision; do
  if [[ -x "$helper" ]]; then
    ok "gbatch-vision -> $helper"
    FOUND_VISION=1
    break
  fi
done
if [[ -z "${FOUND_VISION:-}" ]]; then
  warn "未检测到 gbatch-vision（gbatch image 将缺少本地 Apple Vision OCR）"
fi

for helper in /opt/homebrew/lib/gemini-mcp/bin/swarm-window-launcher /usr/local/lib/gemini-mcp/bin/swarm-window-launcher; do
  if [[ -x "$helper" ]]; then
    ok "swarm-window-launcher -> $helper"
    FOUND_LAUNCHER=1
    break
  fi
done
if [[ -z "${FOUND_LAUNCHER:-}" ]]; then
  warn "未检测到 swarm-window-launcher（无法自动在 Gemini App 开新窗口）"
fi

echo ""
echo "=== 3. 本地常驻服务（Swarm Dashboard & GeminiAXBridge） ==="
if curl -sS --max-time 2 http://127.0.0.1:56432/api/health 2>/dev/null | grep -q '"swarm":true'; then
  ok "Swarm Dashboard 在线: http://127.0.0.1:56432"
else
  warn "Swarm Dashboard 未运行（可执行 swarm-dashboard 或 ./scripts/install.sh --with-daemon）"
fi

TOKEN_FILE="${HOME}/.swarm-mcp/ax-bridge.token"
if [[ -f "${TOKEN_FILE}" ]]; then
  AX_HEALTH="$(curl -sS --max-time 2 -H "Authorization: Bearer $(cat "${TOKEN_FILE}")" http://127.0.0.1:56433/health 2>/dev/null || true)"
  if echo "${AX_HEALTH}" | grep -q '"authorized":true'; then
    ok "GeminiAXBridge 在线且已获辅助功能授权 (127.0.0.1:56433)"
  elif echo "${AX_HEALTH}" | grep -q '"ok":true'; then
    warn "GeminiAXBridge 在线但未获辅助功能授权：请前往「系统设置 → 隐私与安全性 → 辅助功能」勾选 GeminiAXBridge"
  else
    warn "GeminiAXBridge 未响应（请启动 packages/ax-bridge/GeminiAXBridge.app）"
  fi
else
  warn "未找到 ~/.swarm-mcp/ax-bridge.token（GeminiAXBridge.app 尚未首次启动）"
fi

echo ""
echo "=== 4. Google / Gemini 网络 TLS 连通性（检测 googleapis vs google.com 分流脑裂） ==="
for host in upload.googleapis.com content-push.googleapis.com push.clients6.google.com accounts.google.com gemini.google.com; do
  res="$(curl -sS -o /dev/null -w "http=%{http_code} ssl=%{ssl_verify_result} time=%{time_total}s" --max-time 5 "https://${host}/" 2>&1 || true)"
  if echo "${res}" | grep -q 'ssl=0' && ! echo "${res}" | grep -q 'http=000'; then
    ok "${host} (${res})"
  else
    fail "${host} 异常 -> ${res}（将导致图片上传 -1200 或 Cookie 刷新 curl 35，详见 prompts/02-network-and-proxy-setup.md）"
  fi
done

echo ""
echo "=== 检查汇总: PASS=${PASS} WARN=${WARN} FAIL=${FAIL} ==="
[[ "${FAIL}" -eq 0 ]]
