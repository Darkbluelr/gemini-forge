# 参与贡献与安全规范

欢迎提交 PR、Issue 或你从 Gemini Desktop App 诊断日志中发现的底层行为记录。

## 提交前必检清单

1. **零敏感信息（硬门禁）**：
   - 严禁提交真实的 `config.json`、API Key、代理订阅 URL、节点密码、`ax-bridge.token`、个人邮箱、本机绝对用户名路径或私有业务仓名。
   - 推送前运行：
     ```bash
     gitleaks detect --no-git --source .
     ```
2. **本地回归测试全绿**：
   ```bash
   # gbatch + gbatch image 单元测试
   GBATCH_BIN=./bin/gbatch python3 tests/test_gbatch.py

   # swarm-orchestrator (swarmctl / dashboard / launcher / supervisor) 单元测试
   cd packages/swarm-orchestrator && npm ci --ignore-scripts && npm test

   # Swift 源码类型检查
   swiftc -typecheck -framework AppKit -framework ApplicationServices -framework Security \
     packages/ax-bridge/src/main.swift \
     packages/ax-bridge/src/SwarmAutoResume.swift \
     packages/ax-bridge/src/LocalBridgeServer.swift

   # AXPress 有界重试策略
   tests/ax-bridge/run_axpress_retry_policy_tests.sh

   # SafetyGuard + foreground input guard red-team suites
   tests/ax-bridge/run_safety_tests.sh
   swiftc -typecheck -framework Foundation -framework CoreGraphics -framework ImageIO -framework Vision \
     bin/gbatch-vision.swift
   swiftc -typecheck -framework AppKit -framework ApplicationServices \
     packages/swarm-orchestrator/src/macos_launcher.swift
   ```
3. **安全边界不可弱化**：
   - 严禁放宽 `GeminiAXBridge` 的高危安全黑名单与 `BridgeSafetyGuard`（`rm -rf`、`git push`、`git reset --hard`、`sudo`、敏感凭据路径等）。
   - 严禁在 `packages/swarm-orchestrator/test/supervisor.js` 中绕过 `SWARM_LAUNCHER_BIN` / `SWARM_AX_BRIDGE_URL` 沙箱隔离（单测绝不允许触碰真实的 Gemini.app）。
4. **保持 Skill 压缩包同步**：
   - 修改 `skill/gemini-engineering/SKILL.md` 后，请重新打包 `skill/gemini-engineering.zip`：
     ```bash
     cd skill && rm -f gemini-engineering.zip && zip -rq gemini-engineering.zip gemini-engineering -x '*.DS_Store' '__MACOSX/*'
     ```
