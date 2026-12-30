# Gemini Forge on Windows

Gemini Forge 的 Windows 支持按**两阶段**推进，避免盲写 UI 自动化导致的脆弱适配：

- **阶段一（当前分支已就绪）**：`gbatch`、`gbatch image`（Windows WinRT 离线 OCR + 像素诊断）、`swarmctl`、跨看板文件锁、Worktree 隔离、实时 Web 看板（`127.0.0.1:56432`）、PowerShell 安装/体检/卸载脚本。
- **阶段二（由 Windows 真机 AI 承接）**：`GeminiUIABridge`（C#/.NET 8 + Windows UI Automation + 系统托盘），严格实现 `127.0.0.1:56433` 本地 HTTP 契约，无缝接入现有 2.4 万行 `SwarmSupervisor` 与 Web 看板。

---

## 阶段一：快速安装与验证

### 前置依赖

- Windows 10 / 11
- Python 3.10+：`winget install Python.Python.3.12`
- Node.js 18+：`winget install OpenJS.NodeJS.LTS`
- 强烈建议安装 `ripgrep` 与 `ast-grep`：
  ```powershell
  winget install BurntSushi.ripgrep.MSVC
  npm install -g @ast-grep/cli
  ```

### 一键安装

```powershell
# 1. 拉取分支
git fetch origin
git checkout feat/windows-phase1

# 2. 轻量单窗模式（仅 gbatch + WinRT 离线 OCR）
.\scripts\install.ps1 -GbatchOnly

# 或完整阶段一（含 swarmctl + Web 看板 + 开机计划任务）
.\scripts\install.ps1 -WithDaemon
```

### 验证安装

打开一个**新的 PowerShell 终端**执行：

```powershell
# 环境体检
.\scripts\doctor.ps1

# 运行 gbatch 单元测试
python tests\test_gbatch.py

# 运行 swarm-orchestrator 单元测试
cd packages\swarm-orchestrator
npm test
```

若未使用 `-WithDaemon`，可手动启动看板：

```powershell
swarm-dashboard
```

随后在浏览器打开 `http://127.0.0.1:56432`，并在 Windows 版 Gemini Desktop App 的 Skills 中上传 `skill/gemini-engineering.zip`。

---

## 阶段二：Windows UIA Bridge 交接

请先确保 **Windows 版 Gemini Desktop App 已打开并进入任务模式**，然后运行探针脚本采集真实控件树：

```powershell
.\windows\probe-gemini-uia.ps1
```

探针会在 `windows\uia-probe-report.json` 输出进程信息、渲染框架线索（WebView2 / Electron / WinUI 3）、UIA 控件树快照及诊断日志目录探测结果。

随后将 [`prompts/07-windows-phase2-handoff.md`](../prompts/07-windows-phase2-handoff.md) 发给 Windows 端的 AI 助手，按 [`windows/BRIDGE-CONTRACT.md`](./BRIDGE-CONTRACT.md) 的接口契约实现 `GeminiUIABridge` 并真机联调即可。
