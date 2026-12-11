# 可直接粘贴的规则模板

> 若你的 Mac 为 Intel 芯片（Homebrew 位于 `/usr/local/bin`），请将下方路径中的 `/opt/homebrew/bin` 替换为 `/usr/local/bin`。

## 1. 追加到你的代码仓库根目录 `GEMINI.md`（最高权重，推荐）

```markdown
- **Gemini Desktop App 专用批处理协议（仅限 Gemini Desktop App 任务模式生效，不影响其他 IDE Agent）**：
  - 严禁调用内置 `view_file`（代码/文本）、`grep_search`、`list_dir`、`find_by_name`；不要探测未挂载的 `serena`/`context7`（仅当任务需要 Playwright 做真机 UI 交互验收时，允许调用最多 1 次 `list_mcp` 后走 `execute_mcp`）；
  - 读/搜/符号导航/校验/批量执行统一经 `run_command` 调用 `/opt/homebrew/bin/gbatch`：
    * 批量读：`gbatch read a.ts:1-120 b.ts:40-140`
    * 检索与目录：`gbatch refs <pattern> --scope <dir>`、`gbatch tree --scope <dir>`
    * 语法树符号与大纲：`gbatch sym <Name> [<Name2>...] --scope <dir>`、`gbatch outline <file|dir>`（先看结构再按行精读）
    * 改码按形态选工具：单文件含引号/反斜杠/模板字符串/正则或多处改动优先用原生 `multi_replace_file_content` / `replace_file_content` / `write_to_file`（禁写 `python3 - <<'PY' .replace()` 改码脚本）；跨文件或须原子生效用 `gbatch patch <<'JSON' ... JSON`
    * 并发校验：`gbatch check -c "cmd1" -c "cmd2"`（默认并发压进 10 秒同步返回，减少 `command_status` 轮询；有前后依赖时加 `--serial`）
    * 一次调用混合批处理：`gbatch batch <<'JSON' {"steps":[{"read":["a.ts:1-80"]},{"sym":{"names":["Foo"],"scope":"src"}},{"refs":{"pattern":"Foo","scope":"src"}},{"patch":[...]},{"check":["<test>"]}]} JSON`（只读步骤并行、patch 原子、失败即停）；同一轮只发 1 个 `run_command`，后台命令用 `command_status` 且 `WaitDurationSeconds=45`
    * 离线读图/截图诊断：`gbatch image shot1.png shot2.png`（本地 Apple Vision OCR + 黑白屏/主题/坐标诊断，0 网络依赖；仅当网络正常且需像素级美学评审时才对图片使用 `view_file`）。
```

---

## 2. 粘贴到 Gemini App「设置 → 保存的信息（Saved Info）」（作为兜底）

```text
本地编码统一通过 run_command 调用 /opt/homebrew/bin/gbatch：1. 禁对代码用 view_file，改用 `gbatch read a.ts:1-120 b.ts:40-140` 并发精读；截图优先 `gbatch image`；2. 禁调 grep_search/list_dir/find_by_name，改用 `gbatch refs`/`tree`/`sym`/`outline`；3. 单文件复杂引号/正则改动用原生 multi_replace_file_content，跨文件原子改码用 `gbatch patch <<'JSON' ... JSON`；4. 禁空探 list_mcp（仅 Playwright 验收时限用 1 次），校验用 `gbatch check -c "cmd1" -c "cmd2"`；5. 多窗协同用 /opt/homebrew/bin/swarmctl，严禁轮询空等。
```
