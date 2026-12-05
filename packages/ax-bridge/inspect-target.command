#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "${PROJECT_DIR}"

echo "============================================================"
echo "  GeminiAXBridge - 目标应用 UI 树与按钮检查 (--inspect)"
echo "============================================================"
echo ""

TARGET_FROM_CFG="$(python3 -c 'import json; print(json.load(open("config.json")).get("target_app_name","").strip())' 2>/dev/null || true)"

if [[ -z "${TARGET_FROM_CFG}" ]]; then
  ./gemini-ax-bridge --list-apps
  echo ""
  read "TARGET_NAME?请输入要检查的目标应用名称（复制上方 Name 列）: "
else
  echo "当前 config.json 中的目标应用为: ${TARGET_FROM_CFG}"
  read "INPUT_NAME?直接回车检查该应用，或输入其他应用名: "
  TARGET_NAME="${INPUT_NAME:-$TARGET_FROM_CFG}"
fi

if [[ -z "${TARGET_NAME}" ]]; then
  echo "未指定应用名，已取消。"
  exit 0
fi

OUT_FILE="${PROJECT_DIR}/logs/inspect_dump.txt"
mkdir -p "${PROJECT_DIR}/logs"
echo ""
echo "正在开启 AXManualAccessibility 并扫描 \"${TARGET_NAME}\" ..."
./gemini-ax-bridge --inspect --app "${TARGET_NAME}" | tee "${OUT_FILE}"
echo ""
echo "完整结果已保存到: ${OUT_FILE}"
