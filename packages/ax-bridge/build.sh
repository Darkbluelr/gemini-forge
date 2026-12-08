#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_BUNDLE="${PROJECT_DIR}/GeminiAXBridge.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
PLIST_PATH="${CONTENTS_DIR}/Info.plist"
BIN_PATH="${MACOS_DIR}/GeminiAXBridge"

mkdir -p "${MACOS_DIR}" "${PROJECT_DIR}/logs"

if [[ ! -f "${PLIST_PATH}" ]]; then
  echo "[0/3] 生成 Info.plist -> ${PLIST_PATH}"
  cat > "${PLIST_PATH}" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>GeminiAXBridge</string>
    <key>CFBundleDisplayName</key>
    <string>GeminiAXBridge</string>
    <key>CFBundleExecutable</key>
    <string>GeminiAXBridge</string>
    <key>CFBundleIdentifier</key>
    <string>com.gemini-forge.ax-bridge</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAccessibilityUsageDescription</key>
    <string>需要辅助功能权限以监听目标应用窗口 UI 树，并在安全过滤通过后直接对按钮执行 AXPress 静默点击。</string>
</dict>
</plist>
PLIST
fi

if [[ ! -f "${PROJECT_DIR}/config.json" && -f "${PROJECT_DIR}/config.example.json" ]]; then
  echo "[0/3] 从模板初始化 config.json"
  cp "${PROJECT_DIR}/config.example.json" "${PROJECT_DIR}/config.json"
  chmod 600 "${PROJECT_DIR}/config.json"
fi

echo "[1/3] 编译 Swift 源码 -> ${BIN_PATH}"
swiftc -O \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreAudio \
  -framework Security \
  "${PROJECT_DIR}/src/main.swift" \
  "${PROJECT_DIR}/src/SwarmAutoResume.swift" \
  "${PROJECT_DIR}/src/LocalBridgeServer.swift" \
  -o "${BIN_PATH}"

echo "[2/3] 应用本地 ad-hoc 代码签名 (com.gemini-forge.ax-bridge)"
codesign --force --deep --sign - --identifier com.gemini-forge.ax-bridge "${APP_BUNDLE}"

echo "[3/3] 校验签名与可执行权限"
chmod +x "${BIN_PATH}" "${PROJECT_DIR}/gemini-ax-bridge" "${PROJECT_DIR}/inspect-target.command" "${PROJECT_DIR}/build.sh"
codesign --verify --verbose=2 "${APP_BUNDLE}"

echo ""
echo "✅ 编译打包完成：${APP_BUNDLE}"
echo "提示：双击 GeminiAXBridge.app 即可在顶部菜单栏自动运行，首次运行请在「系统设置 → 隐私与安全性 → 辅助功能」勾选授权。"
