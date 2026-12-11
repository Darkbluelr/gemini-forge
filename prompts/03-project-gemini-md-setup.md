# 03 · 项目级 `GEMINI.md` 自动适配提示词

> **用法**：在你的任意业务代码仓库中，把下方提示词发给 AI 助手，即可生成适配该仓库的 `GEMINI.md` 与 `gbatch` 门禁规范。

```markdown
请你扫描我当前这个代码仓库的目录结构、技术栈与校验命令，将 `Gemini Forge` 的批处理编码规范以最小增量写入仓库根目录的 `GEMINI.md`（若已存在 `GEMINI.md` 或 `AGENTS.md`，完整保留所有既有条款，严禁覆盖或删改）。

请完成以下 4 步：
1. **只读侦察仓库**：
   - 读取既有治理文件（`AGENTS.md` / `GEMINI.md` / `CLAUDE.md`）。
   - 识别包管理器与核心命令（`package.json`、`pyproject.toml`、`Cargo.toml`、`go.mod`、`Package.swift` 等），锁定最精准的：
     * Gate A：定向单元测试命令
     * Gate B：静态类型检查与局部 Lint 命令
     * 必要运行时前提（虚拟环境、环境变量、路径等）
2. **输出最小修改计划并等待我确认**：
   - 新增 `Gemini Desktop App 专用批处理协议（仅限 Gemini Desktop App 任务模式生效，不影响其他 IDE Agent）` 章节：
     * 严禁调用内置 `view_file`（代码/文本）、`grep_search`、`list_dir`、`find_by_name`；不要探测未挂载的 `list_mcp`（仅外部 Harness 审查或 Playwright UI 交互验收时按需限调 1 次 `list_mcp`）；
     * 代码审查一律走外部本地 Harness（如 Codex / Antigravity / Claude Code），严禁调用内置云端子代理审代码（内置子代理仅限无需读取本地目录或少量内联非代码信息的任务）；
     * 代码读/搜/符号导航/校验统一走 `run_command` + `/opt/homebrew/bin/gbatch`（`read / refs / tree / sym / outline / check / batch`；如为 Intel Mac 请自动替换为 `/usr/local/bin/gbatch`）；
     * 改码按形态选工具：单文件含引号/反斜杠/模板字符串/正则或多处修改用原生 `multi_replace_file_content` / `replace_file_content` / `write_to_file`（禁写 `python3 - <<'PY' .replace()` 改码脚本）；跨文件或原子改码用 `gbatch patch <<'JSON' ... JSON`；
     * 本地截图与 UI 验收优先走 `/opt/homebrew/bin/gbatch image <图片路径...>`（离线 Apple Vision OCR + 视觉像素诊断）；
     * 给出本项目可直接复制执行的并发校验命令示例：`gbatch check -c "<Gate A>" -c "<Gate B>"`。
   - 若支持多窗口协同，同步加入破坏性 Git 命令禁止清单与并发工作区保护条款。
3. **落盘与真实校验**：
   - 经我确认后写入 `GEMINI.md`，并真实运行一次写入的 `gbatch read` 与 `gbatch check` 命令验证 `exit_code == 0`。
4. **生成一段 200 字以内的 Saved Info 兜底文本**，供我粘贴到 Gemini App「设置 → 保存的信息」。
```
