# GeminiAXBridge（本地 AX Bridge 与后台安全审批引擎）

面向 macOS Gemini Desktop App（任务模式 / Task Mode）的原生 Swift 辅助功能引擎：不移动鼠标、不抢夺窗口焦点，一方面提供安全的后台弹窗自动审批，另一方面在 `127.0.0.1:56433`（Bearer Token 鉴权）暴露本地 **AX Bridge** 供 `swarm-orchestrator` 的 Supervisor 与无右键开窗器调用。

## 核心能力

- **后台无侵入安全审批**：基于 `AXUIElement` / `AXObserver` + `AXPress`，支持中英文按钮与快捷键剥离（自动跳过 `Always allow` / `始终允许` 等过度授权按钮）。
- **双运行模式**（菜单栏一键切换，热生效）：
  - **黑名单全自动模式（`blacklist_only`，默认）**：普通开发工具自动放行；始终硬拦截高危命令（`rm -rf`、`git push`、`reset --hard`、`sudo`、`curl | sh`、`npm publish`、`DROP TABLE` 等）、敏感路径（`~/.ssh`、`.env`、`.aws`、`.git/hooks`、`/etc/`、`../`）、高危工具（邮件/日历/信息/通讯录/AppleScript/浏览器表单与支付）以及 Gemini 权限扩大提示。
  - **严格白名单模式（`strict`）**：仅自动放行已登记的安全工具与只读命令前缀，未登记工具交由人工确认。
- **故障恢复**：AXPress 瞬时失败按 700ms、1.5s、10.1s 有界退避重试；红旗会话滚动到底后仍未识别到按钮时，45 秒后重新检查。真正的安全拦截和卡片无响应继续暂停并告警。
- **0ms 内存缓存本地 AX Bridge (`127.0.0.1:56433`)**：
  - 仅监听 loopback，凭 `~/.swarm-mcp/ax-bridge.token`（`0600`）鉴权；
  - `GET /health`：返回授权状态、目标进程 PID、启动锁与外部 Supervisor 租约状态；
  - `GET /sidebar`：从每秒刷新的前 48 行内存缓存 0ms 返回侧边栏会话列表及真实 `is_in_progress` 流式状态（**不点鼠标、不右键、不抢焦点**）；
  - `POST /inspect-chat` & `POST /reply-chat`：受 `BridgeSafetyGuard` 保护，供 Supervisor 读取停流窗口末尾消息或安全回复「继续」；
  - `POST /launch-workers`：代理 TCC 辅助功能权限拉起 `swarm-window-launcher`，让后台 `launchd` 常驻的 `swarm-dashboard` 也能稳定开窗。
- **单调度器租约保护**：配合 Swarm Supervisor 使用时，默认在 `config.json` 将 `swarm_auto_resume.enabled` 设为 `false`，由 Node.js Supervisor 作为单一调度器，并支持自动租约心跳（`~/.swarm-mcp/supervisor-active.json`）防止多实例调度冲突。

## 构建与首次使用

```bash
# 1. 编译打包 GeminiAXBridge.app（自动生成 Info.plist、ad-hoc 签名并从 config.example.json 初始化 config.json）
./build.sh

# 2. 启动菜单栏常驻 App
open GeminiAXBridge.app

# 3. 首次运行或重新编译后，前往：
#    系统设置 → 隐私与安全性 → 辅助功能 → 勾选 GeminiAXBridge
```

- 配置文件：本仓库仅跟踪脱敏模板 [`config.example.json`](./config.example.json)，首次 `./build.sh` 会自动生成本地 `config.json`（已被 `.gitignore` 忽略）。
- 命令行排查：`./gemini-ax-bridge --list-apps`、`./gemini-ax-bridge --inspect --app Gemini`。

自动化依赖 Gemini 的无障碍树、macOS 辅助功能授权和应用响应状态，无法保证百分之百无人值守。Gemini 的“Allow”仍可能对敏感操作再次询问，“Always allow”则会取消后续确认；桥接器会继续跳过“Always allow”，并保留高危命令、凭据路径、外发/付款、全盘访问和系统权限拦截。
