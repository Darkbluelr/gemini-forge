# 可直接粘贴的规则模板

> 若你的 Mac 为 Intel 芯片（Homebrew 位于 `/usr/local/bin`），请将下方路径中的 `/opt/homebrew/bin` 替换为 `/usr/local/bin`。

## 1. 追加到你的代码仓库根目录 `GEMINI.md`（最高权重，推荐）

```markdown
- **Gemini Desktop App 专用批处理协议（仅限 Gemini Desktop App 任务模式生效，不影响其他 IDE Agent）**：
  - 严禁调用内置 `view_file`（代码/文本）、`grep_search`、`list_dir`、`find_by_name`、`replace_file_content`、`write_to_file` 与未启用的 `list_mcp`；
  - 全部代码读/搜/改/验统一经 `run_command` 调用 `/opt/homebrew/bin/gbatch`：
    * 批量读：`gbatch read a.ts:1-120 b.ts:40-140`
    * 检索与目录：`gbatch refs <pattern> --scope <dir>`、`gbatch tree --scope <dir>`
    * 跨文件原子改码：`gbatch patch <<'JSON' ... JSON`
    * 并发校验：`gbatch check -c "cmd1" -c "cmd2"`（默认并发压进 10 秒同步返回，减少 `command_status` 轮询；有前后依赖时加 `--serial`）
    * 一次调用混合批处理：`gbatch batch <<'JSON' {"steps":[{"read":["a.ts:1-80"]},{"refs":{"pattern":"Foo","scope":"src"}},{"patch":[...]},{"check":["<test>"]}]} JSON`（只读步骤并行、patch 原子、失败即停）；同一轮只发 1 个 `run_command`，后台命令用 `command_status` 且 `WaitDurationSeconds=45`
    * 离线读图/截图诊断：`gbatch image shot1.png shot2.png`（本地 Apple Vision OCR + 黑白屏/主题/坐标诊断，0 网络依赖；仅当网络正常且需像素级美学评审时才对图片使用 `view_file`）。
```

---

## 2. 粘贴到 Gemini App「设置 → 保存的信息（Saved Info）」（作为兜底）

```text
本地编码任务统一通过 run_command 调用 /opt/homebrew/bin/gbatch：1. 禁止对代码/文本调用 view_file，改用 `gbatch read a.ts:1-120 b.ts:40-140` 单轮并发批量读；看截图优先用 `gbatch image <路径...>` 本地离线 OCR 与视觉诊断；2. 禁止调用 grep_search / list_dir / find_by_name，改用 `gbatch refs <pattern> --scope <dir>` 与 `gbatch tree --scope <dir>`；3. 禁止跨文件零散调用 replace_file_content / write_to_file，合并为 1 次 `gbatch patch <<'JSON' ... JSON` 原子落盘；4. 禁止调用 list_mcp 或拆多轮跑校验，验证阶段用 `gbatch check -c "cmd1" -c "cmd2"` 单轮并发跑完最小精准检查，减少 command_status 轮询；5. 多窗口协同仅用 /opt/homebrew/bin/swarmctl，严禁轮询空等，遇 [SWARM_IDLE] 或 NEXT_RUNNABLE=0 立即结束本轮。
```
