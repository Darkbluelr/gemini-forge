# Gemini Forge

<p align="center">
  <strong>把官方 macOS Gemini Desktop App（任务模式）武装成日常编码主力</strong><br/>
  Batch CLI · Offline Apple Vision OCR · Zero-MCP Multi-Window Swarm · Automated Supervisor · Native macOS AX Bridge
</p>

<p align="center">
  <img alt="Platform" src="https://img.shields.io/badge/macOS-Apple%20Silicon%20%7C%20Intel-000000?logo=apple" />
  <img alt="Python" src="https://img.shields.io/badge/Python-3.10%2B-3776AB?logo=python&logoColor=white" />
  <img alt="Node.js" src="https://img.shields.io/badge/Node.js-18%2B-339933?logo=node.js&logoColor=white" />
  <img alt="Swift" src="https://img.shields.io/badge/Swift-AX%20%26%20Vision-F05138?logo=swift&logoColor=white" />
  <img alt="License" src="https://img.shields.io/badge/License-MIT-blue.svg" />
</p>

> 官方 Gemini Desktop App 自带旗舰模型与充裕订阅额度，但默认用于中大型项目编码时，受限于串行工具派发、读文件走云端上传、大仓搜索超时、缺少多窗并行协同以及频繁审批中断，体验与 **Antigravity / Claude Code / Codex** 等专业编码 Agent 存在明显代差。  
> **Gemini Forge** 基于对 `diagnostic*.log` 诊断日志的定量剖析与 **5,000+ 次生产级工具调用** 实测，用一套纯本地开源工具链补齐这些短板——**既可轻量单窗当编码主力，也可按需开启多窗并行与 0%→100% 自动调度闭环**。
>
> **Windows 用户**：阶段一（`gbatch` + Windows WinRT 离线 OCR + `swarmctl` + 实时 Web 看板）已就绪，请查看 [`windows/README.md`](./windows/README.md) 使用 `.\scripts\install.ps1` 安装；阶段二（`GeminiUIABridge` 后台审批与全自动闭环）的 UIA 探针与契约见 [`windows/BRIDGE-CONTRACT.md`](./windows/BRIDGE-CONTRACT.md)。

---

## 目录

- [为什么用 Gemini Forge](#为什么用-gemini-forge)
- [安全与风控说明](#安全与风控说明)
- [性能基准对比](#性能基准对比)
- [系统架构](#系统架构)
- [快速开始](#快速开始)
- [AI 自动配置提示词库](#ai-自动配置提示词库)
- [仓库目录结构](#仓库目录结构)
- [核心模块说明](#核心模块说明)
- [客户端底层机制剖析](#客户端底层机制剖析)
- [环境体检与日志诊断](#环境体检与日志诊断)
- [致谢与许可](#致谢与许可)

---

## 为什么用 Gemini Forge

### 装完之后，与 Antigravity 的体验差距有多小？

很多人尝试用 Gemini Desktop App 写项目后很快放弃，不是模型不够强，而是**默认工具链路太慢、太容易断**。Gemini Forge 不魔改客户端，而是通过「单次命令折叠批量读写改验 + 离线读图 + 零 MCP 多窗协同 + 后台安全桥接」，把日常高频编码体验拉到与 Antigravity 同一个量级：

| 编码能力维度 | 默认 Gemini Desktop App | **Gemini Forge 改造后** | 专业编码 Agent（如 Antigravity） |
| :--- | :--- | :--- | :--- |
| **读代码与跨文件改码** | `1/1` 串行调用；`view_file` 走云端上传（中位 `3.61s`） | **`gbatch` 单轮并发读多文件 + 原子跨文件补丁**（单次均值 `0.41s`，耗时降 **76%**） | 原生多工具并行读写与编辑 |
| **大仓检索与目录浏览** | 内置 `grep_search` 超时率 `14.7%` | **`gbatch refs / tree`**（封装 `ripgrep` 毫秒返回，自动忽略依赖与锁文件，**0 超时**） | 原生 `ripgrep` / LSP 检索 |
| **测试、类型检查与 Lint** | 超过 `10s` 转后台，频繁 `command_status` 空等 | **`gbatch check` 默认并发执行**，把多项只读检查压进 `10s` 同步返回，只输出失败摘要 | 内置终端快速回显 |
| **前端截图与 UI 验收** | 附件走云端上传，代理分流异常时易 100% 失败 | **`gbatch image` 纯离线 Apple Vision OCR（`~0.66s`）** + 代理对齐后原生上传 **100%** 稳定 | 内置浏览器与视觉检查 |
| **多任务并行（对标 Subagent）** | 仅单窗；挂外部 MCP 轮询 1 小时烧光配额 | **零 MCP `swarmctl` + 实时 Web 看板 + 跨看板文件锁 + Stop-on-Idle（等待 0 配额消耗）** | 原生 Subagent / 多代理编排 |
| **长任务续航与审批体验** | 撞 120 步或断流就停住；弹窗全靠手动反复点 | **`SwarmSupervisor` 自动续跑 / 换新窗 / 终验结项** + **`GeminiAXBridge` 后台无侵入安全审批** | 内置自动执行策略与长程任务 |
| **订阅成本与模型能力** | 直接用现有 Gemini 订阅额度 | **继续直接吃 Gemini 订阅额度**，无需额外按量购买高价编码 API | 各自独立订阅或按量计费 |

> **坦诚说明差异**：Gemini Desktop App 本身不是 IDE，因此不会像 Antigravity 那样自带内联 Diff 编辑器或内置浏览器面板；此外原生 Apple Vision OCR 与 AX Bridge 面向 macOS。但在**真实工程交付（需求开发、模块重构、Bug 定位、单测与类型检查闭环、多波次并行推进）**上，装完 Gemini Forge 后的 Gemini Desktop App 已经完全可以作为日常主力编码工具使用。

### 按需分层启用（不强制全家桶）

你可以完全按自己的习惯和风险偏好选择启用哪一层：

- **档位 1 · 轻量单窗主力（推荐大多数人起步）**：运行 `./scripts/install.sh --gbatch-only` + 导入 Skill + 写入项目 `GEMINI.md`。**零常驻守护进程、零 UI 自动化、零辅助功能权限**，100% 人工交互，立刻获得 76% 工具提速、大仓 0 超时和离线读图能力。
- **档位 2 · 多窗协同 + 无人值守闭环**：运行 `./scripts/install.sh --with-daemon` 并启动 `GeminiAXBridge.app`。把大型需求拆成互斥波次交给多个窗口并行开发，由 Web 看板、`SwarmSupervisor` 与后台安全审批接管繁琐重复操作。

---

## 安全与风控说明

在安装任何能执行本地命令或辅助点击的工具前，安全边界必须讲透。Gemini Forge 按**三道独立防线**设计，全部源码开源可审计：

### 1. 本机执行与代码安全（Fail-Closed，绝不盲放高危操作）

- **高危操作永久硬拦截**：`GeminiAXBridge` 内置高危安全黑名单与 `BridgeSafetyGuard`，即使开启后台自动审批，也**永久拦截**以下操作并交由人工确认：
  - 破坏性 Shell / Git 命令：`rm -rf`、`git push`、`git reset --hard`、`git clean`、`git checkout --`、`sudo`、`curl | sh`、`npm publish`、`DROP TABLE`、`killall`、`shutdown` 等；
  - 敏感凭据与系统路径：`~/.ssh`、`.env`、`.aws`、`.git/hooks`、`/etc/`、路径穿越 `../`；
  - 敏感界面与非开发工具：含密码框（`AXSecureTextField`）的弹窗、系统设置/钥匙串进程，以及邮件、日历、信息、通讯录、AppleScript、浏览器填表与支付类工具；
  - **自动跳过过度授权**：永远不点击 `Always allow` / `始终允许`，仅处理单次确认。
- **双审批模式热切换**：菜单栏可随时在 `blacklist_only`（默认：安全开发操作自动放行，高危项硬拦截）与更保守的 **`strict` 严格白名单模式**（仅放行已登记的只读工具与白名单命令前缀，其余全部暂停等你确认）之间切换。
- **原子改码与工作区隔离**：`gbatch patch` 默认拒绝修改当前工作目录之外的文件，写入前全量内存预检（任一失配 **0 写入**），写盘异常整批回滚；`swarmctl lock` 与内置 Skill 共同防止并发窗口覆盖彼此改动或误跑破坏性 Git 命令。

### 2. 数据隐私与本地通信安全（纯本地、零遥测）

- **零遥测、零云端中转**：本仓库不收集任何使用数据，不含任何私有地址或第三方统计。
- **减少本地源码外传**：代码阅读与截图诊断默认由 `gbatch read` / `gbatch image` 在本机直接完成，不再每次把本地文件上传到 Google Scotty 服务器。
- **严格回环监听与鉴权**：所有本地 HTTP 服务仅绑定 `127.0.0.1`，绝不暴露局域网或公网：
  - Swarm Dashboard (`127.0.0.1:56432`)：写操作接口强制 CSRF Token 与 `Origin` 校验；
  - AX Bridge (`127.0.0.1:56433`)：强制 `~/.swarm-mcp/ax-bridge.token`（`0600` 权限）Bearer Token 鉴权。
- **凭据最小暴露**：可选的轻量决策模型配置仅写入本地 `chmod 600` 的 `config.json`（已加入 `.gitignore`），状态接口 `/api/supervisor/state` 永不回显 API Key。

### 3. 账号合规与风控建议

本方案仅驱动**未修改的官方 macOS Gemini Desktop App**，**不抽取 OAuth Token、不搭建第三方 API 反代、不做多号池轮询**。但多窗高并发自动化仍会形成区别于人工单窗的流量特征，建议按以下实践控制风险：

1. **按需选择自动化程度**：若对自动化零容忍，仅安装 `./scripts/install.sh --gbatch-only`（纯本地批处理 CLI，零 UI 自动化，100% 人工操作）。
2. **隔离主力个人账号**：开启多窗无人值守调度时，不要使用绑定核心个人数据（Gmail / Drive / 照片）的主力 Google 账号，建议使用独立正常订阅账号。
3. **固定单一干净出口 IP**：务必按 [`prompts/02-network-and-proxy-setup.md`](./prompts/02-network-and-proxy-setup.md) 手动固定单一稳定节点并关闭测速自动切换；多窗并发建议优先使用独享静态干净 IP，避免在万人共用节点上持续高并发运行。
4. **合理控制并发与节流**：`SwarmSupervisor` 默认并发上限设为 **6 路**（日常推荐 **4 ~ 6 路**，避免长期满载撞击 5 小时配额墙）；`GeminiAXBridge` 默认已启用 `1000 ~ 3800ms` 审批随机延迟与 `12 次/分钟` 频率上限。
5. **正确理解 `3p_tool_sybill_policy` / `POLICY_DECISION_DENY`**：该报错来自 Google 客户端工具调用防间接提示词注入安全分类器对**单个会话上下文**（如超长上下文压缩或含大量规则指令的文件内容）的误判保护，**并非账号风控封禁**；`SwarmSupervisor` 会拉黑该旧会话并最多自动换 **1 次**干净新窗恢复，若同一任务在新窗内再次命中则暂停交人工核查具体文件内容。

---

## 性能基准对比

以下数据来自对大型 TypeScript / Python / Rust 仓库中 **5,000+ 次真实工具调用** 的 `diagnostic*.log` 逐行统计：

| 指标 | 默认内置工具 + 多 MCP | Gemini Forge（`gbatch` + `swarmctl` + `Supervisor` + 稳态 TUN） |
| :--- | :--- | :--- |
| **`run_command`（`gbatch`）命中率** | `23% ~ 39%` | **`85% ~ 97.3%`**（单轮折叠 5~15 步读写搜改验） |
| **单次工具平均耗时** | `1.72s`（`view_file` 中位 `3.61s`） | **`0.41s`**（耗时降低 **76%**） |
| **文本 `view_file` / 内置搜索超时** | `view_file` 占 43%，`grep_search` 超时率 `14.7%` | **`0%` 文本上传，`0` 搜索超时** |
| **本地截图与图片诊断** | 依赖云端上传（代理异常时 `0/22` 失败） | **`gbatch image` 离线 Apple Vision OCR `0.66s`** + 代理对齐后原生上传 **469/469 (100%)** |
| **`command_status` 后台轮询** | 高达 `17.5%`（每小时空等 `534s`） | **`0% ~ 6.3%`**（`gbatch check` 默认并发压进 10s 同步窗口） |
| **多窗口协作等待开销** | MCP 轮询 1 小时耗尽 5h 配额 | **`0` 次 `execute_mcp`，等待期 `0` 配额消耗（Stop-on-Idle）** |
| **长周期多波次交付** | 撞 120 步/停流/跨波次需人工介入 | **`SwarmSupervisor` 自动续跑、释放死锁、洁净交接并触发终验结项** |

---

## 系统架构

```mermaid
flowchart TB
    User["Web 控制台<br/>http://127.0.0.1:56432"] --> Dashboard["Swarm Dashboard + SwarmSupervisor<br/>(Node.js LaunchAgent)"]

    subgraph Gemini["Gemini Desktop App (并发上限 15 · 默认自动调度 6，可配至 12)"]
        Mgr["Manager 会话<br/>拆波次 · 写契约 · Stop-on-Idle"]
        W1["Worker 会话 1..N<br/>统一通过 run_command 调用本地 CLI"]
    end

    subgraph FastCLI["零 MCP 本地 CLI 层 (/opt/homebrew/bin)"]
        GBatch["gbatch<br/>read / refs / tree / sym / outline / patch / check"]
        GVision["gbatch image (gbatch-vision)<br/>离线 Apple Vision OCR + 像素诊断"]
        SwarmCTL["swarmctl<br/>claim / lock(跨看板防撞) / done / finish"]
    end

    subgraph AXLayer["原生 macOS 无障碍桥接层 (127.0.0.1:56433 · Bearer Token)"]
        AXBridge["GeminiAXBridge.app<br/>后台黑名单审批 · 0ms 侧边栏缓存 · TCC 启动代理"]
        Launcher["swarm-window-launcher<br/>无右键开窗 · 不可变 conversationId · 自动恢复焦点"]
    end

    Board[("磁盘看板 SSOT<br/>.swarm/*.json")]

    Mgr --> SwarmCTL
    W1 --> GBatch
    W1 --> GVision
    W1 --> SwarmCTL
    SwarmCTL --> Board
    Dashboard <--> Board
    Dashboard <-->|"Bearer Token"| AXBridge
    AXBridge -->|"AXUIElement / AXPress"| Gemini
    AXBridge -->|"TCC Proxy"| Launcher
    Launcher --> Gemini
```

---

## 快速开始

### 方式 A：通过提示词让 AI 自动部署（推荐）

1. 克隆仓库到本地：
   ```bash
   git clone https://github.com/Darkbluelr/gemini-forge.git ~/Projects/gemini-forge
   ```
2. 复制 [`prompts/01-install-and-verify.md`](./prompts/01-install-and-verify.md) 发给你的 AI 助手（Antigravity / Claude Code / Codex / Gemini），自动完成安装、编译、单元测试与环境检查。
3. 若检查结果提示网络异常（图片上传 `-1200` 或 Cookie 刷新 `curl 35`），继续发送 [`prompts/02-network-and-proxy-setup.md`](./prompts/02-network-and-proxy-setup.md) 由 AI 诊断并修复代理配置。

### 方式 B：终端手动安装

环境要求：macOS 13+（Apple Silicon / Intel）、Xcode Command Line Tools（`swiftc`）、Python 3.10+、Node.js 18+，建议安装 `ripgrep` 与 `ast-grep`（`brew install ripgrep ast-grep`，分别用于极速文本检索与多语言语法树级 `gbatch sym / outline`）。

```bash
# 选项 1（轻量单窗主力，零常驻服务/零 UI 自动化）：
./scripts/install.sh --gbatch-only

# 选项 2（完整版：含多窗编排、实时看板 LaunchAgent 与 GeminiAXBridge.app）：
./scripts/install.sh --with-daemon

# 若选择完整版，启动原生无障碍桥接服务（首次请在 系统设置 -> 隐私与安全性 -> 辅助功能 勾选 GeminiAXBridge）
open packages/ax-bridge/GeminiAXBridge.app

# 全链路体检（依赖、二进制、常驻服务、AX 授权及 Google 核心域名 TLS）
./scripts/doctor.sh

# 在 Gemini Desktop App 中完成基础设置：
# - 左侧「自定义 -> Skills」上传 skill/gemini-engineering.zip（停用冲突旧 Skill）
# - 停用冗余本地 MCP，将规则模板写入项目根目录 GEMINI.md（见 templates/GEMINI-snippet.md）
# - 完整版可在浏览器访问 http://127.0.0.1:56432 打开看板与 Supervisor 控制台
```

---

## AI 自动配置提示词库

针对因人而异的本机配置（不同代理软件、不同业务仓库门禁、不同中转决策模型），仓库内置了 6 份结构化提示词，详见 [`prompts/README.md`](./prompts/README.md)：

| 序号 | 提示词 | 用途 |
| :---: | :--- | :--- |
| `01` | [`prompts/01-install-and-verify.md`](./prompts/01-install-and-verify.md) | 自动完成全套安装、编译、回归测试与环境体检 |
| `02` | [`prompts/02-network-and-proxy-setup.md`](./prompts/02-network-and-proxy-setup.md) | **代理网络诊断与配置**：排查 `*.google.com` / `*.googleapis.com` 分流脑裂、修复上传 `-1200` 与 `curl 35`、拦截 QUIC、配置长连接保活 |
| `03` | [`prompts/03-project-gemini-md-setup.md`](./prompts/03-project-gemini-md-setup.md) | 扫描业务代码仓库，自动生成适配的 `GEMINI.md` 规则与双门禁命令 |
| `04` | [`prompts/04-swarm-wave-planning.md`](./prompts/04-swarm-wave-planning.md) | 作为 Manager 将大型需求拆分为 `write_scope` 互斥的多波次 Swarm 看板 |
| `05` | [`prompts/05-supervisor-and-ax-bridge-setup.md`](./prompts/05-supervisor-and-ax-bridge-setup.md) | 联调 `SwarmSupervisor`（0%→100% 自动调度）与 `GeminiAXBridge`、接入轻量决策模型 |
| `06` | [`prompts/06-log-audit-and-diagnostics.md`](./prompts/06-log-audit-and-diagnostics.md) | 运行 `scripts/gemini-log-audit.mjs` 定量审计诊断日志并输出针对性优化项 |

---

## 仓库目录结构

```text
gemini-forge/
├── README.md                                   # 项目主页文档
├── LICENSE                                     # MIT License
├── CONTRIBUTING.md                             # 贡献与安全脱敏规范
├── bin/
│   ├── gbatch                                  # 零依赖 Python 3 批处理 CLI（read/refs/tree/sym/outline/patch/check/image）
│   └── gbatch-vision.swift                     # Apple 原生 Vision OCR + 视觉像素诊断源码
├── packages/
│   ├── swarm-orchestrator/                     # 零 MCP 多窗编排器：swarmctl、实时看板、SwarmSupervisor、窗口启动器
│   │   ├── src/                                # supervisor.js, dashboard.js, swarmctl.js, launcher.js, macos_launcher.swift 等
│   │   └── test/                               # 沙箱隔离回归测试套件
│   └── ax-bridge/                              # macOS 原生无障碍审批与 AX Bridge 服务 (GeminiAXBridge.app)
│       ├── build.sh                            # 自动生成 Info.plist、编译打包与 ad-hoc 签名
│       ├── config.example.json                 # 完整脱敏配置模板
│       └── src/                                # main.swift, SwarmAutoResume.swift, LocalBridgeServer.swift
├── prompts/                                    # 6 份开箱即用的 AI 自动配置提示词
├── scripts/
│   ├── install.sh                              # macOS 一键安装器（支持 --with-daemon / --gbatch-only）
│   ├── doctor.sh                               # 全链路依赖、服务与 Google 核心域名 TLS 体检
│   ├── uninstall.sh                            # 安全卸载脚本
│   └── gemini-log-audit.mjs                    # Gemini Desktop App 诊断日志流式分析器
├── skill/
│   ├── gemini-engineering/SKILL.md             # 5 阶段工程交付与 gbatch 约束 Skill 源码
│   ├── gemini-engineering.zip                  # 可直接导入 Gemini App 的成品包
│   ├── swarm-orchestrator/SKILL.md             # 多波次写域互斥 Swarm DAG 首席架构师规划 Skill 源码
│   └── swarm-orchestrator.zip                  # 可直接导入 Gemini App 的 Swarm 编排包
├── templates/
│   ├── GEMINI-snippet.md                       # 仓库 GEMINI.md 与 Saved Info 模板
│   ├── clash-mihomo-override.yaml              # Clash Verge Rev / Mihomo 稳态长连接覆写模板
│   └── com.gemini-forge.dashboard.plist.template # LaunchAgent 常驻配置模板
└── tests/
    └── test_gbatch.py                          # gbatch 单元测试（并发读、原子回滚、并发 check、image 诊断）
```

---

## 核心模块说明

### 1. `gbatch` + `gbatch image`（批处理引擎与离线读图）

| 子命令 | 用法示例 | 能力说明 |
| :--- | :--- | :--- |
| **`read`** | `gbatch read a.ts:1-120 b.ts:40-140` | 多线程并发读多文件行段，带行号与总行数保护，自动跳过二进制，零网络上传 |
| **`refs`** | `gbatch refs SymbolName --scope src,tests` | 封装 `rg`，默认屏蔽 `node_modules`/`target`/`.venv`/锁文件，消除大仓检索超时 |
| **`tree`** | `gbatch tree --scope src --depth 3 --glob "*.tsx"` | 轻量目录树枚举，替代易超时的内置 `find_by_name` |
| **`sym`** | `gbatch sym useFoo Store --scope src` | 基于 `ast-grep`（需 `brew install ast-grep`）的语法树级定义 + 调用点（py/ts/tsx/js/swift/rust/go），注释和字符串不误中；同名多定义时显式告警（按名字匹配，不做类型消歧） |
| **`outline`** | `gbatch outline src/foo.ts src/bar.py` | 只返回函数/类/方法名 + 行号，不含函数体，用于先定位再按行范围精读 |
| **`patch`** | `gbatch patch <<'JSON' ... JSON` | 两阶段跨文件原子补丁：内存全量预检，任一失配 0 写入，写盘异常整批回滚 |
| **`check`** | `gbatch check -c "cmd1" -c "cmd2"` | 默认并发执行只读校验，尽量压在 `10s` 同步返回线内；有依赖时加 `--serial` |
| **`batch`** | `gbatch batch <<'JSON' {"steps":[{"read":[...]},{"refs":{...}},{"run":"..."},{"patch":[...]},{"check":[...]}]} JSON` | 一次工具调用跑完「读→搜→改→测」：连续只读步骤并行，`patch` 原子屏障，失败后续步骤自动跳过；桌面 App 的 `run_command` 全局串行排队，合并调用直接省掉整轮模型往返 |
| **`image`** | `gbatch image shot1.png shot2.png` | 调用原生 Apple `Vision` 进行中英双语 OCR（输出 `[x%,y%]` 坐标）+ 主题/主色调/黑白屏检测，纯离线 `~0.66s` |

### 2. `packages/swarm-orchestrator`（零 MCP 多窗编排与 `SwarmSupervisor`）

- **`swarmctl` CLI**：通过内置 `run_command` 读写 `.swarm/<board>.json`，执行 `join` / `create` / `claim` / `lock` / `progress` / `done` / `finish`，彻底移除 MCP 轮询空转。
- **跨看板活跃锁防护**：`swarmctl lock` 扫描同项目所有未结项看板的活跃锁（默认 fail-closed 原子拦截，自动放行已结项/已完成/`>90m` 僵尸锁，并支持显式 `--allow-shared` 共享编辑留痕）。
- **实时多项目看板 (`http://127.0.0.1:56432`)**：
  - 自动发现本地工作区项目并支持浏览器顶部一键切换项目或通过 `+ 项目` 添加目录；
  - 看板列表按完成度从低到高（`0% → 100% ✓`）稳定升序排列，结合侧边栏实时流式状态准确区分 `跑 / 停`；
  - 顶部展示 `Gemini实跑 X · 看板占槽 Y/6`，支持单看板级「自动调度 / 仅观测」切换、跨看板锁冲突告警与决策卡片。
- **`SwarmSupervisor`（0%→100% 自动调度器）**：通过 AX Bridge 0ms 缓存感知会话存活与不可变 `conversationId`，自动续跑 120 步停流会话、零 LLM 确定性恢复云端子代理回调丢失本机命令通道、催补 `swarmctl done`、释放死锁并开启洁净新会话接管、自动推进下一波并在全部完成时唤醒终验 Manager 完成 `swarmctl finish`。

### 3. `packages/ax-bridge`（`GeminiAXBridge.app`）

- 基于 macOS `AXUIElement` / `AXObserver` / `AXPress` 的原生后台服务，不移动鼠标、不抢占焦点，并自动排除 `.appex` 等后台扩展进程，确保始终仅挂载常规主应用窗口；
- 对瞬时 AXPress 失败执行有界重试，暂时未识别到按钮的红旗会话会在 45 秒后复检；安全拦截和无响应卡片仍保持暂停与告警；
- 内置高危安全黑名单与 `BridgeSafetyGuard`，支持 `blacklist_only` / `strict` 双模式热切换；
- 仅监听 `127.0.0.1:56433`（`~/.swarm-mcp/ax-bridge.token` Bearer 鉴权），提供 `/health`、0ms 内存缓存 `/sidebar`、`/inspect-chat`、`/reply-chat` 与 TCC 代理 `/launch-workers`。

---

## 客户端底层机制剖析

以下 11 项结论均来自对 `~/Library/Caches/com.google.GeminiMacOS/Logs/diagnostic*.log` 的逐行统计：

1. **任务模式后端固定 `1/1` 串行派发工具**：100% 请求均为 `Received tool call with 1 function`。提速只能通过 **Tool Collapsing**——在单次 `run_command` 中完成批量操作。
2. **`view_file` 读本地代码会先上传至 Google Scotty 服务器**：约 87% 调用走云端上传（中位 `3.61s`、P90 `8.26s`），网络抖动时极易超时。代码/文本统一走 `gbatch read`，截图优先走离线 `gbatch image`。
3. **`run_command` 硬参数为 `wait=10000ms, net=false`**：超过 10 秒自动转后台并诱发 `command_status` 轮询；`gbatch check` 默认并发可将多项校验压回 10 秒同步完成。
4. **冗余外部 MCP 在 Gemini App 中带来显著开销**：`execute_mcp` 桥接延迟高于 `run_command`、受 ~25s 超时限制，且挂载过多工具易触发 `RegisterDevice code=13` 与孤儿进程。
5. **指令覆盖优先级为 `Saved Info < Skill < 仓库 GEMINI.md ≤ 首条 Prompt`**：需停用旧版冲突 Skill，并以 `gemini-engineering` Skill + 仓库 `GEMINI.md` + Saved Info 形成一致约束。
6. **`*.googleapis.com` 与 `*.google.com` 分流脑裂**：对话主通道走 `*.googleapis.com`，但图片上传走 `push.clients6.google.com`、每 50 分钟 OAuth 刷新走 `accounts.google.com`。若代理将两者分流到不同节点，会出现能聊天但上传 100% 报 `-1200`、Cookie 刷新报 `curl 35`。需通过 [`prompts/02-network-and-proxy-setup.md`](./prompts/02-network-and-proxy-setup.md) 统一节点并拦截 QUIC（UDP 443）。
7. **并发任务窗口实测硬上限为 15**：满 15 路并发时单进程 CPU 易触及 `100%` 并偶发工具派发超时；`SwarmSupervisor` 默认将自动调度上限设为 `6`（日常均衡档；高强度冲刺可上调至 `12`，相对 15 窗硬上限预留余量）。
8. **客户端 `GetCustomizationCatalog` 订阅者线性累积**：长时间新开数十个会话后，每次窗口聚焦触发的并发 `GetCustomizationCatalog` RPC 会从 `1` 线性增长至 `50~60+`。建议每完成一大波任务后在空闲间隙 `Cmd+Q` 重启一次 Gemini App 清零。
9. **云端子代理回调回合偶发未挂载本机 `client:run_command`**：当任务调用内置云端子代理并在服务端回调唤醒（`Automated subagent execution update`）时，桌面端可能未随回调挂载本机命令通道，导致任务卡在收尾前等待回复「继续」。`SwarmSupervisor` 已内置确定性零 LLM 快速恢复（独立计数，不消耗异常续跑额度）。
10. **同卷全量目录备份阻塞 5s `CLIENT_TIMEOUT`**：当连接的项目位于系统盘且触发全量备份时，桌面端会在单线程 actor `ConnectedFolderServiceImpl` 上同步克隆整个项目目录（含 `.venv`、`node_modules` 的数万个文件，耗时可达数十至上百秒），直接把并行 `run_command` 挤死在 5 秒 `CLIENT_TIMEOUT`。将含大量依赖文件的重型仓库放在独立 APFS 卷（如外置 SSD）可显著避免该类卡顿。
11. **`fastmcp` 系 MCP 在 macOS Seatbelt 沙箱下触发 `list_mcp` 25s 超时**：若全局 `~/.gemini/config/mcp_config.json` 挂载了默认写入 `~/Library/Application Support/fastmcp` 的 MCP 服务，在 Gemini Desktop App 沙箱内会因 `PermissionError` 崩溃并导致每次握手 25s 100% 超时；需通过包装脚本设置 `FASTMCP_CHECK_FOR_UPDATES=off` 并将 `FASTMCP_HOME` 回退至 `$TMPDIR`。

---

## 环境体检与日志诊断

```bash
# 全链路依赖、服务、AX 授权与 Google 核心域名 TLS 检查
./scripts/doctor.sh

# 流式分析当日 Gemini Desktop App 诊断日志（支持 --minutes 60）
node scripts/gemini-log-audit.mjs

# 卸载已安装的 CLI 与 LaunchAgent（不触碰任何业务仓库）
./scripts/uninstall.sh
```

**推荐健康基线**：
- `run_command` 占比 `>= 80%`（理想 `90%~97%`），10s 同步返回率 `>= 90%`；
- 文本 `view_file`、`execute_mcp`、`grep_search` / `find_by_name` 超时为 **`0`**；
- `[AttachmentUpload]` 成功率 **`100%`**，OAuth Cookie 失败 **`0`**，`iRPC:14 / 9` 为 **`0`**；
- `GetCustomizationCatalog` 并发峰值 `>= 50` 时择机重启一次 Gemini App。

---

## 致谢与许可

- 本项目基于 [MIT License](./LICENSE) 开源。
- `packages/swarm-orchestrator` 基于 MIT 协议的 [Pratik-3706/swarm_mcp](https://github.com/Pratik-3706/swarm_mcp) 扩展构建。
