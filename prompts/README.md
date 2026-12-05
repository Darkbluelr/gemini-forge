# AI 自动配置提示词库

本目录包含 6 份面向 **Antigravity / Claude Code / Codex / Gemini** 等本地编码代理的结构化提示词。  
将对应文件内的代码块完整复制发给你的 AI 助手，它会先做只读诊断、自动备份既有配置、按你的本机环境安全落盘，并执行真实命令验收。

| 序号 | 文件 | 目标 | 适用时机 |
| :---: | :--- | :--- | :--- |
| `01` | [01-install-and-verify.md](./01-install-and-verify.md) | 安装 `gbatch`、`gbatch-vision`、`swarmctl`、看板服务、`GeminiAXBridge.app` 与 LaunchAgent 并跑通全套单测 | 首次部署 |
| `02` | [02-network-and-proxy-setup.md](./02-network-and-proxy-setup.md) | 诊断并修复本机代理配置（Clash / Mihomo / Surge / Sing-box 等）：解决上传 `-1200`、Cookie `curl 35`、`code=14 → 9` 断流与分流脑裂 | 图片无法上传、长任务易断流或延迟过高 |
| `03` | [03-project-gemini-md-setup.md](./03-project-gemini-md-setup.md) | 扫描业务代码仓库，自动注入专属 `GEMINI.md` 规范与双门禁命令 | 接入新代码仓库 |
| `04` | [04-swarm-wave-planning.md](./04-swarm-wave-planning.md) | 作为 Manager 将大型需求拆解为 `write_scope` 互斥的多波次 Swarm 看板 | 启动大型并行开发/重构 |
| `05` | [05-supervisor-and-ax-bridge-setup.md](./05-supervisor-and-ax-bridge-setup.md) | 联调 `SwarmSupervisor`（0%→100% 自动调度）与 `GeminiAXBridge`、配置轻量决策模型与并发护栏 | 开启多窗自动调度 |
| `06` | [06-log-audit-and-diagnostics.md](./06-log-audit-and-diagnostics.md) | 运行 `scripts/gemini-log-audit.mjs` 全量体检 Gemini 客户端日志并定位瓶颈 | 性能排查与阶段复盘 |

> **安全约定**：每份提示词均内置隐私脱敏与修改前备份规则，严禁输出你的代理订阅、节点密码、API Key 或其他敏感凭据。
