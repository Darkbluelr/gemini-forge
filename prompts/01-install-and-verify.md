# 01 · 自动安装与验收提示词

> **用法**：先克隆本仓库到本地（默认 `~/Projects/gemini-forge`），然后把下面代码块整段发给你的 AI 助手。

```markdown
请你帮我在当前这台 macOS 上完整部署 `Gemini Forge`（仓库路径：`~/Projects/gemini-forge`，如在我机器的其他目录请先确认），包含 `gbatch` + `gbatch-vision` + `swarm-orchestrator`（`swarmctl` / `swarm-dashboard` / `SwarmSupervisor`）+ `GeminiAXBridge.app` 及常驻 LaunchAgent。

请按以下步骤执行并汇报真实命令输出（严禁口头声称通过）：

1. **环境预检（只读）**：
   - 检查 macOS 架构（Apple Silicon `/opt/homebrew` vs Intel `/usr/local`）、`python3`（>=3.10）、`node`（>=18）、`swiftc`、`rg`、`ast-grep`（若缺 `rg` / `ast-grep` 请提示安装 `brew install ripgrep ast-grep`）。
   - 检查是否已有既有 `config.json`，严禁覆盖我已配置的 API Key 或安全策略。

2. **执行安装**：
   - 进入仓库目录运行 `./scripts/install.sh --with-daemon`（如我仅需单窗口批处理，改用 `--gbatch-only`）。
   - 确认全部产物落位：
     * `gbatch` + `gbatch-vision`
     * `swarmctl` + `swarm-dashboard` + `swarm-window-launcher`
     * `packages/ax-bridge/GeminiAXBridge.app`（含自动生成 `Info.plist`、ad-hoc 签名与模板 `config.json`）
     * `com.gemini-forge.dashboard` LaunchAgent（`http://127.0.0.1:56432`）

3. **回归测试**：
   - 运行 `python3 tests/test_gbatch.py`（确认核心 read/refs/sym/outline/patch/check 全部通过）。
   - 在已安装的 `swarm_mcp` 目录运行 `npm test`（确认全绿，且单测运行在隔离沙箱内，不触碰真实 Gemini.app）。

4. **全链路体检**：
   - 运行 `./scripts/doctor.sh` 并汇总每项状态。
   - 若 `GeminiAXBridge` 尚未获得辅助功能授权，请给出 3 步开启指引（打开 `GeminiAXBridge.app` → 系统设置 → 隐私与安全性 → 辅助功能勾选）。
   - 若 Google 6 域名 TLS 检查存在 `[FAIL]`，明确提示我继续使用 `prompts/02-network-and-proxy-setup.md` 修复网络。
   - 最后提醒我在 Gemini Desktop App 中上传 `skill/gemini-engineering.zip`（如需多波次 DAG 架构规划，可一并上传 `skill/swarm-orchestrator.zip`）、停用旧版冲突 Skill 与多余自定义 MCP，并访问 `http://127.0.0.1:56432` 确认控制台在线。
```
