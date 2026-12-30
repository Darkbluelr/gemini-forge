# Windows 端交接提示词（阶段一验收 + 阶段二 `GeminiUIABridge` 开发）

> 将本文件内容直接发送给 **Windows 机器上的 AI 编程助手**（Gemini Desktop App / Codex / Claude Code / Antigravity）。

---

请帮我在当前 Windows 机器上完成 **Gemini Forge** 的阶段一验收，并基于真实 Windows 版 Gemini Desktop App 的 UIA 控件树推进阶段二（`GeminiUIABridge`）。

## 第一步：验收阶段一（跨平台 CLI + 看板）

1. 确认当前仓库已切到 `feat/windows-phase1` 分支（或已合并该分支）。
2. 运行以下命令完成安装与回归测试，逐项汇报结果：
   ```powershell
   .\scripts\install.ps1
   .\scripts\doctor.ps1
   python tests\test_gbatch.py
   cd packages\swarm-orchestrator
   npm test
   ```
3. 额外实测两条命令确认 Windows 端体验无编码/路径问题：
   - `gbatch read README.md:1-30`
   - 找一张本地 `.png` 截图测试 `gbatch image <截图路径>`（验证像素诊断 + Windows WinRT 离线 OCR）。
4. 如发现任何 Windows 路径、PowerShell 引号、UTF-8 编码或 `npm test` 兼容性问题，直接就地修复并补充回归测试。

## 第二步：探测 Windows 版 Gemini Desktop App 的真实 UIA 结构

1. 确认我已打开 **Windows 版 Gemini Desktop App** 并停留在任务模式界面。
2. 运行探针脚本：
   ```powershell
   .\windows\probe-gemini-uia.ps1
   ```
3. 读取生成的 `windows\uia-probe-report.json`，向我汇报 5 个关键结论：
   - 渲染框架是 WebView2 / Electron 还是原生 WinUI 3？
   - 侧边栏会话列表是否在 UIA 树中可见？每个会话项是否有稳定的 `AutomationId`？
   - 聊天消息区、流式停止按钮、底部输入框与发送按钮的定位特征是什么？
   - 审批确认弹窗的按钮定位特征是什么？能否用 `InvokePattern` 在**不抢前台焦点**的前提下点击？
   - Windows 版诊断日志的实际目录路径和文件名格式是什么（如与 `scripts/gemini-log-audit.mjs` 默认候选目录不同，顺手补上）？

## 第三步：按契约实现阶段二 `packages/win-uia-bridge`

在确认第二步可行后，严格按照 [`windows/BRIDGE-CONTRACT.md`](../windows/BRIDGE-CONTRACT.md) 的接口契约与安全红线：

1. 在 `packages/win-uia-bridge/` 下用 **C# (.NET 8 + `FlaUI.UIA3` + 托盘图标)** 实现 `GeminiUIABridge`。
2. 必须严格满足：
   - 仅监听 `127.0.0.1:56433`，校验 `%USERPROFILE%\.swarm-mcp\ax-bridge.token`；
   - 完整实现 `/health`、`/sidebar`、`/inspect-chat`、`/send-reply`、`/clear-blue-dot`、`/launch-workers` 6 个端点；
   - 完整移植 `BridgeSafetyGuard`（含 Windows 高危命令黑名单）、`blacklist_only`/`strict` 双模式托盘切换、永不点击 `Always allow`、以及基于 `GetLastInputInfo` 的用户输入防打扰保护。
3. 真机联调 `SwarmSupervisor`（`http://127.0.0.1:56432`）与 `GeminiUIABridge`，验证看板可识别 Windows Gemini 实例、读取侧边栏、自动审批安全命令、拦截高危命令，并能通过 `/launch-workers` 启动 Worker。
