#!/usr/bin/env bash
set -euo pipefail

# 安全卸载已安装的 CLI 与 LaunchAgent（不会删除你的任何业务代码仓库或 .swarm 任务数据）

for label in com.gemini-forge.dashboard; do
  PLIST_DST="${HOME}/Library/LaunchAgents/${label}.plist"
  if [[ -f "${PLIST_DST}" ]]; then
    launchctl bootout "gui/$(id -u)/${label}" 2>/dev/null || true
    rm -f "${PLIST_DST}"
    echo "✅ 已停用并移除 LaunchAgent: ${PLIST_DST}"
  fi
done

for prefix in /opt/homebrew /usr/local "${HOME}/.local"; do
  for bin in gbatch swarmctl swarm-dashboard; do
    if [[ -f "${prefix}/bin/${bin}" ]]; then
      rm -f "${prefix}/bin/${bin}"
      echo "✅ 已移除 ${prefix}/bin/${bin}"
    fi
  done
  if [[ -d "${prefix}/lib/gemini-mcp" ]]; then
    rm -rf "${prefix}/lib/gemini-mcp"
    echo "✅ 已移除 ${prefix}/lib/gemini-mcp"
  fi
done

echo ""
echo "卸载完成。~/.swarm-mcp/ 下的个人看板配置与日志已保留，如需清空请手动删除。"
