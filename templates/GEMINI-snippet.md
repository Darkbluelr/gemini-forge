# 可直接粘贴的规则模板

> 若你的 Mac 为 Intel 芯片（Homebrew 位于 `/usr/local/bin`），请将下方路径中的 `/opt/homebrew/bin` 替换为 `/usr/local/bin`。

## 1. 追加到你的代码仓库根目录 `GEMINI.md`（最高权重，推荐）

```markdown
- **Gemini Desktop App 专用批处理协议（仅限 Gemini Desktop App 任务模式生效，不影响其他 IDE Agent）**：
  - 严禁调用内置 `view_file`（代码/文本）、`grep_search`、`list_dir`、`find_by_name`；**严禁调用 `list_mcp`**，也不要探测未挂载的 `serena`/`context7`（除非特定浏览器/可选工具 Skill 明确说明）；
  - 独立代码审查一律走可读取本地文件夹的外部 Harness（按当前已启用的本地外部 Harness Skill / CLI 协议执行），**严禁使用内置云端子代理进行代码审查**（内置子代理仅限无需读取本地目录或仅需少量内联非代码信息的任务）；
  - 读/搜/符号导航/校验/批量执行统一经 `run_command` 调用 `/opt/homebrew/bin/gbatch`：
    * 批量读：`gbatch read a.ts:1-120 b.ts:40-140`
    * 检索与目录：`gbatch refs <pattern> --scope <dir>`、`gbatch tree --scope <dir>`
    * 语法树符号与大纲：`gbatch sym <Name> [<Name2>...] --scope <dir>`、`gbatch outline <file|dir>`（先看结构再按行精读）
    * 改码按形态选工具：单文件含引号/反斜杠/模板字符串/正则或多处改动优先用原生 `multi_replace_file_content` / `replace_file_content` / `write_to_file`（禁写 `python3 - <<'PY' .replace()` 改码脚本）；跨文件或须原子生效用 `gbatch patch <<'JSON' ... JSON`
    * 并发校验：`gbatch check -c "cmd1" -c "cmd2"`（默认并发压进 10 秒同步返回，减少 `command_status` 轮询；有前后依赖时加 `--serial`）
    * 一次调用混合批处理：`gbatch batch <<'JSON' {"steps":[{"read":["a.ts:1-80"]},{"sym":{"names":["Foo"],"scope":"src"}},{"refs":{"pattern":"Foo","scope":"src"}},{"patch":[...]},{"check":["<test>"]}]} JSON`（只读步骤并行、patch 原子、失败即停）；同一轮只发 1 个 `run_command`，后台命令用 `command_status` 且 `WaitDurationSeconds=45`
    * 离线读图/截图诊断：`gbatch image shot1.png shot2.png`（本地 Apple Vision OCR + 黑白屏/主题/坐标诊断，0 网络依赖；仅当网络正常且需像素级美学评审时才对图片使用 `view_file`）。
    * 单会话 `POLICY_DECISION_DENY` 策略误拦自动交接：立即停止重试被拦命令；若在 Swarm 看板且 `swarmctl` 仍可用，执行 `swarmctl done --task <id> --status todo --summary "【检查点接力】..."` 留存 worktree/commit/审查 `--session` 与下一步指令，并始终在回复末尾附带 `<<<SWARM_HANDOFF>>> ... <<<END_SWARM_HANDOFF>>>`（单窗非 Swarm 任务用 `<<<HANDOFF_PROMPT>>> ... <<<END_HANDOFF_PROMPT>>>`）交接块，供 Supervisor / AX Bridge 自动开干净新窗无缝接力。
```

---

## 2. 粘贴到 Gemini App「设置 → 保存的信息（Saved Info）」（作为兜底）

```text
本地编码统一经 run_command 调 /opt/homebrew/bin/gbatch：1. 禁对代码用 view_file，改用 gbatch read 并发精读；截图优先 gbatch image；2. 禁 grep_search/list_dir/find_by_name/list_mcp，改用 gbatch refs/tree/sym/outline；3. 单文件复杂改码用 multi_replace_file_content，跨文件原子改码用 gbatch patch；4. 代码审查走已启用外部 Harness，禁用内置子代理审代码；5. 多窗协同用 swarmctl，禁轮询。
```
