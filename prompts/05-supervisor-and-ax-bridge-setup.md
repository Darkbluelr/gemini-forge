# 05 · `SwarmSupervisor`（0%→100% 自动调度）与 `GeminiAXBridge` 联调提示词

> **适用场景**：希望开启多窗口 0%→100% 自动调度（自动续跑停流会话、释放死锁并洁净交接、自动推进下一波、90%→100% 自动唤醒终验 Manager 结项）以及后台安全自动审批。
>
> **用法**：把下方提示词整段复制发给你的 AI 助手。

```markdown
请你帮我联调并启用 `Gemini Forge` 的 **GeminiAXBridge（原生 macOS 无障碍桥接）** 与 **SwarmSupervisor（0%→100% 自动调度器）**。

【安全与隐私红线】
- 若我提供 OpenAI 兼容决策模型的 API Key，只写入本地 `chmod 600` 的 `config.json`（已被 `.gitignore` 忽略），严禁写入任何版本控制文件，严禁在日志或回复中明文回显 API Key。
- 严禁放宽 `GeminiAXBridge` 的高危安全黑名单与 `BridgeSafetyGuard`（绝不自动放行 `rm -rf`、`git push`、`git reset --hard`、`sudo`、敏感凭据路径及邮件/日历/支付操作）。

请按以下 5 步检查并落地：
1. **核对 `GeminiAXBridge` 单调度器配置**：
   - 定位本机生效的 `packages/ax-bridge/config.json`（若不存在，从 `config.example.json` 复制并 `chmod 600`）。
   - 确认单调度器开关正确，防止与 Node.js `SwarmSupervisor` 多实例冲突：
     * `swarm_auto_resume.enabled = false`（由 `SwarmSupervisor` 统一决策，`GeminiAXBridge` 专注后台安全审批与 AX Bridge 能力）；
     * `swarm_auto_resume.resume_blue_dot_general_chats = false`（不干预普通非开发会话）；
     * `security_policy.mode` 按我的偏好设为 `blacklist_only`（默认）或 `strict`（严格白名单）。
2. **接入轻量决策模型（可选，强烈推荐）**：
   - 询问我是否需要为 `SwarmSupervisor` 配置一个快速、低成本的 OpenAI 兼容模型（用于阅读停流窗口末尾消息，判断该原地回复「继续」、催补 `swarmctl done`，还是开启洁净新会话接管；不配也可纯规则降级运行）。
   - 若我提供了 `base_url`、`model`、`api_key`，写入 `config.json` 的 `swarm_auto_resume.llm_*` 并执行一次最小连通性校验（不打印 Key）。
3. **验证常驻服务与并发护栏**：
   - 检查 `com.gemini-forge.dashboard` LaunchAgent 是否在线（`http://127.0.0.1:56432/api/health` 返回 `"supervisorApi":true`）。
   - 确认全局自动并发上限 `maxGlobalWorkers` 默认为 `6`（日常均衡档；高强度冲刺可按需调至 `<= 12`，相对 Gemini Desktop App 的 **15 窗硬上限**预留余量）。
   - 确认前台开窗防打扰空闲阈值 `idleBeforeLaunchSec >= 20`（我操作键鼠期间不弹窗抢焦点）。
4. **联调 AX Bridge 连通性**：
   - 请求 `http://127.0.0.1:56433/health`（携带 `~/.swarm-mcp/ax-bridge.token`），确认 `authorized: true` 且已绑定到 `Gemini` 进程；
   - 请求 `http://127.0.0.1:56432/api/supervisor/state`，确认 `bridge.connected: true`、看板与实时侧边栏数据正常。
5. **汇报操作入口**：
   - 简明告诉我如何在 `http://127.0.0.1:56432` 切换单看板的「自动调度 / 仅观测」、全局「暂停调度 / 启用调度」以及手动「唤醒终验 Manager」。
```
