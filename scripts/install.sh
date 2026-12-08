#!/usr/bin/env bash
set -euo pipefail

# Gemini Forge 一键安装脚本 (macOS)
# 用法:
#   ./scripts/install.sh                  # 安装 gbatch + gbatch-vision + swarm-orchestrator + GeminiAXBridge.app
#   ./scripts/install.sh --with-daemon    # 同时安装并启动 macOS LaunchAgent（开机常驻 Dashboard + Supervisor）
#   ./scripts/install.sh --gbatch-only    # 仅安装 gbatch + gbatch-vision（单窗口轻量版）

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WITH_DAEMON=0
GBATCH_ONLY=0

for arg in "$@"; do
  case "$arg" in
    --with-daemon) WITH_DAEMON=1 ;;
    --gbatch-only) GBATCH_ONLY=1 ;;
    -h|--help)
      sed -n '3,8p' "$0"
      exit 0
      ;;
    *)
      echo "未知参数: $arg" >&2
      exit 2
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "❌ 当前安装脚本面向 macOS（Gemini Desktop App）。" >&2
  exit 1
fi

if [[ -d "/opt/homebrew/bin" && -w "/opt/homebrew/bin" ]]; then
  PREFIX="/opt/homebrew"
elif [[ -d "/usr/local/bin" && -w "/usr/local/bin" ]]; then
  PREFIX="/usr/local"
else
  PREFIX="${HOME}/.local"
  mkdir -p "${PREFIX}/bin" "${PREFIX}/lib"
fi

BIN_DIR="${PREFIX}/bin"
LIB_DIR="${PREFIX}/lib/gemini-mcp"
LIB_BIN_DIR="${LIB_DIR}/bin"
NODE_BIN="$(command -v node || true)"
SWIFTC_BIN="$(command -v swiftc || true)"

echo "============================================================"
echo "  Gemini Forge 安装器"
echo "  安装前缀: ${PREFIX}"
echo "  仓库目录: ${REPO_DIR}"
echo "============================================================"

mkdir -p "${BIN_DIR}" "${LIB_BIN_DIR}" "${LIB_DIR}/gbatch"

# [1] 安装 gbatch + 编译原生 Apple Vision OCR (gbatch-vision)
echo "[1/5] 安装 gbatch -> ${BIN_DIR}/gbatch"
cp "${REPO_DIR}/bin/gbatch" "${BIN_DIR}/gbatch"
chmod +x "${BIN_DIR}/gbatch"
cp "${REPO_DIR}/tests/test_gbatch.py" "${LIB_DIR}/gbatch/test_gbatch.py"

if [[ -n "${SWIFTC_BIN}" ]]; then
  echo "[2/5] 编译离线读图引擎 gbatch-vision -> ${LIB_BIN_DIR}/gbatch-vision"
  "${SWIFTC_BIN}" -O \
    -framework Foundation \
    -framework CoreGraphics \
    -framework ImageIO \
    -framework Vision \
    "${REPO_DIR}/bin/gbatch-vision.swift" \
    -o "${LIB_BIN_DIR}/gbatch-vision"
  chmod +x "${LIB_BIN_DIR}/gbatch-vision"
else
  echo "⚠️  未检测到 swiftc（请运行 xcode-select --install），跳过 gbatch-vision 编译（gbatch image 将降级为 sips 基础元数据）"
fi

if [[ "${GBATCH_ONLY}" -eq 1 ]]; then
  echo "✅ --gbatch-only 安装完成。运行 python3 tests/test_gbatch.py 验证。"
  exit 0
fi

if [[ -z "${NODE_BIN}" ]]; then
  echo "❌ 未找到 node（需要 Node.js >= 18）。请先执行 brew install node 后重试。" >&2
  exit 1
fi

# [3] 安装 Swarm Orchestrator (swarmctl + swarm-dashboard + SwarmSupervisor)
echo "[3/5] 安装 swarm-orchestrator -> ${LIB_DIR}/swarm_mcp"
mkdir -p "${LIB_DIR}/swarm_mcp"
rsync -a --delete \
  --exclude 'node_modules' \
  --exclude '.git' \
  --exclude '*.bak.*' \
  "${REPO_DIR}/packages/swarm-orchestrator/" "${LIB_DIR}/swarm_mcp/"

if [[ -f "${LIB_DIR}/swarm_mcp/package.json" ]]; then
  echo "      安装 Node 依赖 (--ignore-scripts)..."
  (cd "${LIB_DIR}/swarm_mcp" && npm ci --ignore-scripts --silent 2>/dev/null || npm install --ignore-scripts --silent)
fi

cat > "${BIN_DIR}/swarmctl" <<EOF
#!/bin/sh
set -eu
exec "${NODE_BIN}" "${LIB_DIR}/swarm_mcp/src/swarmctl.js" "\$@"
EOF
chmod +x "${BIN_DIR}/swarmctl"

cat > "${BIN_DIR}/swarm-dashboard" <<EOF
#!/bin/sh
set -eu
exec "${NODE_BIN}" "${LIB_DIR}/swarm_mcp/src/index.js" dashboard "\$@"
EOF
chmod +x "${BIN_DIR}/swarm-dashboard"

# [4] 编译无右键干扰开窗器
if [[ -n "${SWIFTC_BIN}" ]]; then
  echo "[4/5] 编译窗口启动器 swarm-window-launcher -> ${LIB_BIN_DIR}/swarm-window-launcher"
  "${SWIFTC_BIN}" -O \
    -framework AppKit \
    -framework ApplicationServices \
    -framework CoreAudio \
    "${LIB_DIR}/swarm_mcp/src/macos_launcher.swift" \
    -o "${LIB_BIN_DIR}/swarm-window-launcher"
  chmod +x "${LIB_BIN_DIR}/swarm-window-launcher"
else
  echo "⚠️  缺少 swiftc，跳过 swarm-window-launcher 与 GeminiAXBridge 编译。"
fi

# [5] 编译 GeminiAXBridge.app
if [[ -n "${SWIFTC_BIN}" ]]; then
  echo "[5/5] 编译 GeminiAXBridge.app（AX Bridge + 后台安全审批服务）"
  "${REPO_DIR}/packages/ax-bridge/build.sh"
fi

# 可选：安装并启动 macOS LaunchAgent
if [[ "${WITH_DAEMON}" -eq 1 ]]; then
  PLIST_DST="${HOME}/Library/LaunchAgents/com.gemini-forge.dashboard.plist"
  mkdir -p "${HOME}/Library/LaunchAgents" "${HOME}/.swarm-mcp"
  AX_CFG="${REPO_DIR}/packages/ax-bridge/config.json"
  sed \
    -e "s|__NODE_BIN__|${NODE_BIN}|g" \
    -e "s|__SWARM_ENTRY__|${LIB_DIR}/swarm_mcp/src/index.js|g" \
    -e "s|__HOME__|${HOME}|g" \
    -e "s|__AX_CONFIG__|${AX_CFG}|g" \
    -e "s|__LAUNCHER_BIN__|${LIB_BIN_DIR}/swarm-window-launcher|g" \
    "${REPO_DIR}/templates/com.gemini-forge.dashboard.plist.template" > "${PLIST_DST}"

  launchctl bootout "gui/$(id -u)/com.gemini-forge.dashboard" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "${PLIST_DST}"
  launchctl kickstart -k "gui/$(id -u)/com.gemini-forge.dashboard"
  echo "✅ 已安装并启动常驻 LaunchAgent：com.gemini-forge.dashboard (http://127.0.0.1:56432)"
fi

echo ""
echo "============================================================"
echo "  ✅ 安装完成！下一步："
echo "  1) 运行 ./scripts/doctor.sh 检查工具链、服务状态与 Google 网络"
echo "  2) 打开 packages/ax-bridge/GeminiAXBridge.app"
echo "     并在「系统设置 → 隐私与安全性 → 辅助功能」勾选授权"
echo "  3) 在 Gemini App 上传 skill/gemini-engineering.zip"
echo "  4) 浏览器打开 http://127.0.0.1:56432 查看看板与 Supervisor"
echo "============================================================"
