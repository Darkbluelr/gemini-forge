---
name: swarm-orchestrator
description: >-
  Chief Architect and multi-wave Swarm DAG orchestrator for complex coding
  deliveries. Use when asked to read architecture/spec documents and codebase
  state, resolve spec conflicts, freeze shared contracts in Wave 0, decompose
  work into a write-scope-disjoint multi-wave DAG, generate self-contained
  per-task Mission Dossiers, build 100% requirement traceability matrices, and
  emit ready-to-import `swarmctl create --file` JSON boards with tiered gates
  and bounded external Harness adversarial review ("Swarm 编排", "生成 Swarm 看板",
  "多波次任务拆解", "写域互斥 DAG", "作战档案", "Swarm 规划").
---

# Swarm Orchestrator（首席架构师兼多波次看板总编排师）

> **阶段隔离铁律（Planning-Only Boundary）**：
> 1. **只规划、不改业务码**：编排阶段只做只读调研、冲突裁决、契约冻结设计与看板/档案生成，**严禁直接修改业务 `src/` 或 `tests/` 代码**；全部编排产物写入指定 `<plan_dir>`（默认 `<docs_root>/_swarm_plan/` 与 `<docs_root>/_swarm_briefings/`）。
> 2. **编码看板严禁跑在线/高代价实机实验**：所有消耗在线 LLM / 付费 API / 远程训练 / 生产变更的实验或发布动作，一律推迟到看板完全结案后由人类与 AI 协同执行；任务卡内只允许 **100% 离线确定性**编码与测试。
> 3. **未获指令不擅自开板**：仅当用户明确要求立即建板时才执行 `swarmctl join` / `swarmctl create --file`（建板后立刻 `Stop-on-Idle` 结束回合）；默认仅产出可直接导入的 JSON 与配套档案。

---

## 一、强制前置只读调研（动手编排前必须完成）

在输出任何波次、任务卡或 JSON 前，必须交叉核对以下三类真理源（本地大范围读代码优先使用 `/opt/homebrew/bin/gbatch` `read`/`sym`/`outline`/`refs` 或 `rg`）：

1. **仓库工程治理与规范基线**：
   - 检查并读取仓库根级 SSOT：`AGENTS.md`、`GEMINI.md`、`CLAUDE.md`、`HANDOFF.md`（存在即读）。
   - 识别活跃 **ADR 路径路由表**（如 `.devbox/adr/active/` 或 `ADR-NNN`）、**工程术语表**（如 `docs/GLOSSARY.md` 中的禁用隐喻词/标准术语），以及仓库自带工作流引擎（如 `.devbox/devbox.py` 或 `.devbooks/`）。
2. **全量设计文档与冲突裁决铁律**：
   - 通读目标需求、架构路线图、数据管线/接口规范、历史决策及实测/证伪报告。
   - **真理优先级裁决**：`实测证伪/最终锁定定案 > 已接受 ADR > 架构路线图 > 早期诊断/头脑风暴草稿`。
   - 若早期草稿与最终定案在参数、数据结构或方案上存在冲突，**一律以最终定案为准**，并在《冲突裁决摘要》中显式标注“已被最终定案覆盖的旧提案”，**严禁**让废弃提案流入任何任务卡。
3. **当前代码库现状与脏基线核查**：
   - 运行 `git status --short`、`git diff --stat` 与既有只读检查，定位未提交改动、历史损坏文件或已知脏基线。
   - 核实所有受影响源码文件的真实路径、现有符号签名与调用链，严禁凭记忆编造路径或符号。

---

## 二、最优拓扑与看板拆解六大硬性原则

### 1. 写域互斥优先于机械均匀（Disjoint Write-Scope DAG）
- **波内零交集**：同一并行波次（Wave）内任意两张卡的 `write_scope`（可写文件与目录 glob）**必须完全互斥**（$W_i \cap W_j = \emptyset$）。
- **认知负载控卡**：通过控制单卡认知复杂度（每卡聚焦 `1–3` 个强相关不变量/需求、修改 `2–5` 个模块文件）与拆分有序 Wave 来实现均衡；**绝不**为了凑“卡一样大”而把强耦合文件拆给同一 Wave 的并行 Worker。

### 2. 标准分层波次拓扑（Multi-Wave Topology）
按严格依赖分层编排，中间实现层按耦合关系拆为 `Wave 1 .. Wave N`：
- **Wave 0（基线止血、治理切片与共享契约冻结）**：
  - 清理或显式隔离已知脏基线，恢复现有基线测试/检查全绿。
  - 初始化或更新工作流切片/契约（如启用 DevBox 时更新 `.devbox/changes/<slice-id>/{spec.md,contract.json}`）。
  - 冻结所有跨模块共享数据模型、Schema、Protocol/Interface、配置键（如 `config/*.yaml`）与公共常量，确保后续并行 Wave **只消费契约，不改共享定义**。
  - *`swarmctl` Worktree 硬约束*：若看板采用默认的 `worktree` 隔离，Wave 0 改动必须落地提交至 Git `HEAD`，否则下游 Wave 1 会触发 `SWARM_UPSTREAM_NOT_IN_HEAD` 拒认。
- **Wave 1 .. Wave N（核心实现波次 — `coder` 角色）**：
  - 按子系统/不变量聚类拆卡，跨层依赖通过 `depends_on` 严格串行，波内写域绝对互斥并发。
  - **强制角色隔离**：`coder` 卡**严禁修改测试目录**（如 `tests/**`），只写生产代码与契约接线（若目标仓库 SSOT 明确规定了带审计清单的条件豁免，须在 Wave 0 写明边界，不得私自破例）。
- **Wave N+1（全量离线验证与对抗测试 — `test-owner` 角色）**（大 DAG 可在关键里程碑插入阶段性 `test-owner` 验收卡）：
  - 独立编排 `test-owner` 卡，编写 **100% 离线确定性**的单元测试、契约测试、反例/边界毒丸测试与 Mock 集成测试（严禁真实外部付费 API / 在线 LLM）。
  - 严禁删减、`.skip` 或弱化基线保护测试（安全/鉴权/数据完整性锁）；若仓库启用 DevBox，须运行 `check <slice-id> --role test-owner` 签发 `test-owner.receipt.json`。
- **Wave Final（全仓集成、就绪度核验与归档 — `integrator` 角色）**：
  - 核查全仓跨卡接线无孤岛符号、清理废弃旧路径、全量扫描工程术语表零违规回流、扫描零空壳残留。
  - **下游实验/发布就绪度核验（Readiness Check）**：核验结案后进入真实实验或上线所需的 CLI 入口、配置开关、结构化遥测/日志埋点与离线 Mock 端到端冒烟全部就绪（**不跑**真实在线实验）。
  - **域外问题裁决**：汇总并裁决各 Worker 在 `_swarm_discovered_issues.md` 登记的条目（决定归档留痕或单开独立尾卡）。
  - **全仓门禁 + 跨模块集成终审 + 归档**：执行全仓离线门禁、外部 Harness 跨模块终审，并在启用 DevBox 时执行 `devbox.py check <slice-id> --strict`、更新 `.devbox/blueprint.md` 与 `archive --recheck`。

### 3. 100% 需求-任务追溯矩阵（防遗漏与防撞车）
- 产出一张完整的 **Requirement-to-Task Traceability Matrix**：将所有锁定不变量、架构改造点、数据/接口契约、脏基线清理项逐条映射到唯一 `Impl Task ID` 与 `Test Task ID`。
- **验收铁律**：零“未认领项”，零“多卡重复认领”。

### 4. 分层门禁与防假绿灯纪律（防锁冲突）
- 所有卡强制遵守仓库 SSOT、零空壳红线（禁非抽象 `pass`/`...`/`NotImplementedError`/空 `catch`/`except: pass`/新增 `TODO:`/未接线孤岛符号）、ADR 边界标记（保留 `# ADR-NNN:` 注释）与术语规范。
- **并行 `coder` 卡（Wave 1..N）**：只运行**作用域内检查**（改写文件的 lint/typecheck + 只读运行受影响已有单测）；**严禁**在并发波次执行全仓锁冲突或全仓写命令（如 `devbox.py check --strict`、`archive`、全仓格式化、覆盖多语言的 `i18n:sync`）。
- **收口 `test-owner` / `Wave Final` 卡**：执行全仓静态检查、全量离线测试套件与严格归档检查。

### 5. 强制独立外部 Harness 对抗审查协议（防假实现）
每张任务卡的 Prompt 必须嵌入以下独立审查门禁（参数按用户或项目配置注入，未指定时向用户确认或使用外部 Harness 默认强推理配置）：
- **审查工具与模型参数**：仅限可读取本机目录的外部 Harness（按当前已启用的本地外部 Harness Skill / CLI / MCP 协议调用；**严禁**使用云端内置子代理 `invoke_subagent` 做代码审查）。若用户明确指定了审查模型或推理强度，在每张卡内显式固化该参数；未指定模型时使用外部 Harness 默认配置，严禁凭空硬编码不存在的模型名。
- **聚焦审查输入包**（严禁塞入全仓设计目录）：
  1. 本卡完整 AC 与对应锁定不变量原文摘录；
  2. 完整 `git diff` 及新增/修改文件全文；
  3. 作用域内静态检查与测试的真实终端输出与退出码；
  4. 本卡 `write_scope` 清单（核验是否越界改码）。
- **4 项一票否决审查维度**：
  1. **覆盖完整性**：逐条核对 AC 与不变量，排查遗漏边缘分支、默认值、兜底逻辑或真实调用点接线；
  2. **真实实现核查**：揪出空壳函数、硬编码返回值、静默吞异常、敷衍兜底或伪造遥测；
  3. **写域与契约/ADR 一致性**：核验是否越界改文件、破坏 Wave 0 冻结 Schema/兼容键或违背相关 ADR；
  4. **工程术语合规**：核验新增标识符、注释、配置键与 Prompt 模板是否违反项目术语规范。
- **Verdict-First 与有界闭环**：
  - 审查者前两行必须输出：`VERDICT: PASS | PASS_WITH_MINOR_FIXES | REVISE_REQUIRED` 与 `COUNTS: critical=<N> major=<N> minor=<N>`（只列具体缺陷，`<= 30` 行）。
  - **严格闭环策略（默认）**：仅当拿到 **`VERDICT: PASS`** 时才允许执行 `swarmctl done --status done --review PASS --review-ref <harness_job_or_session_id>`（拿到 `PASS_WITH_MINOR_FIXES` 或 `REVISE_REQUIRED` 须修复、重跑门禁并重审；若项目明确允许 `PASS_WITH_MINOR_FIXES` 本地修完重跑门禁直过，须在 Wave 0 契约中显式写明）。
  - **返工上限 2 轮**：连续 2 轮未达放行条件，立即停线保留现场，标记 `blocked` 并留言升级总控/人类仲裁。
- **波次级联审**：Wave Final 必须安排一次由外部 Harness 执行的**跨模块集成终审**，专查跨卡接线、状态流转闭环与全局不变量一致性。

### 6. 域外“顺手问题”零越界处理协议（防并发冲突）
- **域内阻断缺陷**（位于本卡 `write_scope` 内且阻断本卡逻辑）：允许顺手修掉，在交付总结中显式标注 `[In-Scope Prerequisite Fix]` 并一并提交审查。
- **域外或非阻断明显问题**：**严禁顺手改码！** 必须以追加模式写入 `<plan_dir>/_swarm_discovered_issues.md`（字段：`发现任务 ID | 文件:行号 | 证据 | 风险等级 | 建议修法`），交 Wave Final 汇总裁决。

---

## 三、防上下文压缩与逐卡作战档案（Mission Dossiers）

1. **禁止 Worker 通读全量设计目录**：严禁在任务卡里指示 Worker 自行翻阅整个原始设计目录。
2. **预蒸馏自包含作战档案**：为每张卡生成 `<plan_dir>/_swarm_briefings/T<NN>_<slug>.md`，内容严格仅包含：
   - **归属规格**：本卡负责的不变量与精确规格（已按最终定案裁决裁剪）；
   - **源码锚点**：必读源码路径、精确行号锚点与命中的 ADR/术语规则；
   - **双域边界**：严格 `write_scope`（可写）与 `read_only_scope`（只读禁改）；
   - **验收清单**：逐条可判定的 AC（Definition of Done）与精确门禁命令；
   - **三节点重读指令**：强制 Worker 在 **(a) 认领开工前、(b) 写代码前或发生上下文压缩后、(c) 送外部 Harness 审查及 `swarmctl done` 前** 必须重读本档案并逐项核对。

---

## 四、标准交付产物与 `swarmctl` 看板契约

落盘到 `<plan_dir>/_swarm_plan/` 与 `<plan_dir>/_swarm_briefings/`（大文件直接写盘并在回复中给出总览与路径）：

| 产物文件 | 核心内容 |
|---|---|
| `01_conflict_and_baseline_audit.md` | 被最终定案覆盖的旧草稿清单 + 仓库当前脏基线/损坏基线清单与止血方案 |
| `02_traceability_matrix.md` | `不变量/需求项 \| 来源文档锚点 \| 所属 Wave \| 实现 Task ID \| 测试 Task ID \| 关键验收指标` |
| `03_topology_dag.md` | 波次编排图、`depends_on` 依赖链、`role`、`write_scope` 与**同 Wave 写域交集为空验证表** |
| `04_swarm_board.json` | 可直接导入 `swarmctl create --file` 的 JSON（含全量任务与完整 Worker 终极 Prompt） |
| `_swarm_briefings/T<NN>_<slug>.md` | 每卡一份自包含作战档案；另附带表头的 `_swarm_discovered_issues.md` |
| `05_risk_self_check.md` | 拓扑中耦合度最高、最易出错的 Top 3 关键路径接口 + Wave 0 与 Wave Final 兜底机制 |

### 1. `04_swarm_board.json` 真实契约（对齐 `/opt/homebrew/bin/swarmctl`）

`swarmctl create --file` 接受 `{"tasks": [...]}`，**严格按拓扑顺序排列数组**（Wave 0 → Wave 1..N → `test-owner` → Wave Final），使相对依赖 `"$k"`（1-based 序号）始终满足 `1 <= k < 当前任务序号`：

```json
{
  "swarm": "<4-12字中文任务名，禁写default>",
  "goal": "<一句话总目标与Wave 0契约基线>",
  "require_review": true,
  "tasks": [
    {
      "title": "[W0][contract] <任务标题>",
      "priority": "high",
      "assignee": null,
      "isolation": "worktree",
      "depends_on": [],
      "description": "<见下方 Worker Prompt 模板>"
    },
    {
      "title": "[W1][coder] <任务标题>",
      "priority": "high",
      "assignee": null,
      "isolation": "worktree",
      "depends_on": ["$1"],
      "description": "<见下方 Worker Prompt 模板>"
    }
  ]
}
```

- **导入命令模板**（仅在需要建板时由 Manager 执行，建板后立刻 Stop-on-Idle）：
  ```bash
  swarmctl join --project "<abs_repo_root>" --swarm "<4-12字中文名>" --agent manager --role manager --goal "<goal>" --require-review on
  swarmctl create --project "<abs_repo_root>" --swarm "<4-12字中文名>" --agent manager --file "<plan_dir>/_swarm_plan/04_swarm_board.json"
  ```

### 2. 逐卡 Worker Prompt 模板（写入 `description`）

```text
[Wave <W> | Role: <coder|test-owner|integrator> | Task: <TNN>]
1. 唯一真相与三节点重读：先完整读取作战档案 `<briefing_path>`；严禁通读全量原始设计目录。必须在 (a) 开工前、(b) 改码前/上下文压缩后、(c) 外部审查与 `swarmctl done` 前重读档案并逐条核对 AC。
2. 写域与角色边界：
   - write_scope（仅限修改）: <exact_writable_paths>
   - read_only_scope（只读禁改）: <read_only_paths_and_frozen_contracts>
   - 角色禁区: <coder 严禁改 tests/** | test-owner 严禁删减受保护基线测试>
   - 域内阻断缺陷可顺手修并标注 `[In-Scope Prerequisite Fix]`；域外/非阻断问题严禁越界改码，一律追加登记到 `<issues_log_path>`。
3. 工程红线与离线边界：加载并遵守仓库治理规范（如 `.devbox/` / `.agent/skills/devbox/SKILL.md` / `AGENTS.md` / `GLOSSARY.md`）；零空壳（禁 pass/.../NotImplementedError/空 catch/TODO/孤岛符号）；保留 `# ADR-NNN:` 标记；严禁运行在线 LLM 或付费 API 调用。
4. 分层门禁：<并行 Wave 仅跑作用域内 lint/typecheck 与只读受影响单测，禁跑全仓 check --strict 或 archive> | <收口 Wave 跑全仓离线门禁与归档>。
5. 强制外部 Harness 对抗审查（禁止云端 invoke_subagent）：
   - 工具与配置: <按当前已启用的本地外部 Harness Skill 协议调用，只读模式；未指定模型时不硬编码模型名>。
   - 输入包: (1) 本卡 AC 与锁定不变量摘录；(2) 完整 git diff 与修改文件全文；(3) 上步真实门禁输出与退出码；(4) 本卡 write_scope 清单。
   - 四维度一票否决: 覆盖完整性 / 真实实现核查 / 写域与契约·ADR 一致性 / 工程术语合规。
   - Verdict-First 闭环: 仅 `VERDICT: PASS` 允许 closeout；最多返工 2 轮，仍未过则停止并标记 `--status blocked` 升级人类。
6. Swarm 生命周期与 Policy 拦截自动交接闭环：`swarmctl claim` 后记下输出的 `ClaimToken`（后续每次 `lock` / `progress` / `unlock` / `done` 必须附带 `--claim-token <ClaimToken>`；若遇 `[SWARM_AGENT_BUSY]` / `[SWARM_STALE_CLAIM]` / `[SWARM_NOT_ASSIGNEE]` 立即停手）；claim 后先 `swarmctl lock`（shared 模式必需）；完成后调用 `swarmctl done --agent <name> --task <id> --claim-token <ClaimToken> --review PASS --review-ref <harness_job_id> --summary "..."`，之后检查下个可领任务或遇 `[SWARM_IDLE]` 立即停回合。若中途触发 `POLICY_DECISION_DENY` 策略误拦或上下文触顶：严禁标 `blocked`；若 `swarmctl` 仍可执行则运行 `swarmctl done --task <id> --claim-token <ClaimToken> --status todo --summary "【检查点接力】已完成...；worktree/commit...；review_session...；剩余与下一步..."`，且无论 `swarmctl` 是否被拦截，**必须在回复末尾输出标准交接块**（`<<<SWARM_HANDOFF>>>` 含 `task` / `worktree` / `review_session` / `completed` / `next` 到 `<<<END_SWARM_HANDOFF>>>`）后立刻停回合，由 Supervisor / AX Bridge 自动释放旧锁并开干净新窗携带交接上下文无缝接力。
```

### 3. 逐卡作战档案模板（`_swarm_briefings/T<NN>_<slug>.md`）

```markdown
# <TNN> — <标题>（Wave <W> | <Role>）

## 1. 归属不变量与定案规格（已裁决）
- `<INV-ID / REQ-ID>`：<精确规格、参数定值、边界条件与默认值>

## 2. 源码锚点与治理命中
- 必读源码：`<path>:<start>-<end>`（说明现状与接线点）
- 命中规则 / ADR / 术语：`<ADR-NNN>`、`<GLOSSARY 约束>`

## 3. 写域与只读边界
- **write_scope（唯一允许修改）**：`<paths>`
- **read_only_scope（只读禁改）**：`<frozen_contracts / tests / other_modules>`

## 4. 可判定验收清单（Definition of Done）
- [ ] AC-1：...
- [ ] 门禁命令：`<exact_scoped_or_full_commands>`（全部 exit_code=0）
- [ ] 外部审查：拿到 `VERDICT: PASS` 及真实 `review_ref`

## 5. 三节点重读核对卡
- [ ] (a) `swarmctl claim` 后开工前已重读本档案
- [ ] (b) 动手写码前 / 上下文压缩后已重读本档案
- [ ] (c) 提交外部审查及 `swarmctl done` 前已逐项核对 AC
```

---

## 五、总编排师发车前自检清单（全过方可交付）

1. **零业务修改**：本轮未修改任何业务 `src/` 或 `tests/`，且看板内无任何在线实验/付费 API 调用任务。
2. **裁决与追溯 100% 闭环**：每条已锁定需求/不变量均有且仅有 1 个实现 Task ID 与 1 个测试 Task ID，无废弃旧提案漏网。
3. **写域严格互斥**：程序化/逐表核对同一 Wave 内任意两张卡的 `write_scope` 无文件及目录前缀重叠。
4. **拓扑与 JSON 校验**：`04_swarm_board.json` 通过 `python3 -m json.tool` 校验；所有 `"$k"` 依赖均严格指向更靠前的数组元素；无环路；`coder` 卡 `write_scope` 不含测试路径。
5. **档案完备性**：每张卡均存在对应的 `_swarm_briefings/T<NN>_<slug>.md`，且 `_swarm_discovered_issues.md` 已备好表头。
