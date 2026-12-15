# 06 · Gemini Desktop App 日志体检与性能诊断提示词

> **用法**：跑完一批任务后，或感觉变慢、频繁超时、图片传不上时，把下方提示词发给 AI 助手即可获得完整的定量诊断报告。

```markdown
请你对我本机 Gemini Desktop App 的原生诊断日志（`~/Library/Caches/com.google.GeminiMacOS/Logs/diagnostic*.log`）执行一次只读定量体检，禁止直接倾倒大文件，用流式脚本统计并输出简明中文诊断报告。

请按以下步骤执行：
1. **运行内置体检器**：
   - 执行 `node scripts/gemini-log-audit.mjs`（如我仅关注近期时段可加 `--minutes 60`）。
   - 若发现明显异常（客户端超时 > 5、附件上传失败 > 0、`gbatch` 占比 < 75%、或网络断流），再针对异常时段做 1 次定向下钻分析。
2. **输出核心指标对照表**：
   - `run_command`（`gbatch` + `swarmctl`）占比：基线 **>= 80%**（理想 **90%~97%**），10s 内同步返回率 **>= 90%**；
   - `command_status` 后台轮询：基线 **< 8%**（每次后台命令平均轮询 `<= 1.3` 次）；
   - 代码文本场景下的 `view_file` / `grep_search` / `list_dir` / `find_by_name`：基线 **≈ 0%**（注：单文件复杂改码放开原生 `multi_replace_file_content` / `replace_file_content` / `write_to_file` 属于正常合规用法）；
   - `list_mcp`：基线为 **0**（Zero-MCP 架构下已彻底移除对 `list_mcp` 的依赖）；
   - `[AttachmentUpload]` 成功率：基线 **100%**（若出现 `NSURLErrorDomain -1200`，指出 `*.google.com` 代理分流异常）；
   - `OAuth Cookie` 刷新失败（`curl 35`）、`RegisterDevice failed`、`iRPC code=14/9`：基线均为 **0**；
   - 内存 `Footprint` 与 `GetCustomizationCatalog` 并发峰值（客户端已知订阅者累积现象，达到 **>= 50** 时提醒我在空闲间隙 `Cmd+Q` 重启一次 Gemini App 清零）。
3. **给出 Top 3 优先级修复动作**：
   - 明确归因至「Prompt / Skill 回退」「代理网络分流」「接近 15 窗并发上限拥堵」或「长跑需重启清零」，给出可直接执行的下一步操作。
```
