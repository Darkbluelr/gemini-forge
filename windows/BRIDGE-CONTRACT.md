# Windows Phase 2: `GeminiUIABridge` Local HTTP Contract

`SwarmSupervisor`（`packages/swarm-orchestrator/src/supervisor/ax_client.js`）与 `launcher.js` 通过 **纯本地回环 HTTP JSON 协议** 与底层桌面自动化服务解耦。

Windows 端只需用 **C#（.NET 8 + `System.Windows.Automation` / FlaUI + 系统托盘 `NotifyIcon`）** 实现同名契约的 `GeminiUIABridge`，即可**零修改**接入现有的 2.4 万行 `SwarmSupervisor` 与 Web 看板。

---

## 1. 监听与鉴权规范

- **监听地址**：严格仅绑定 `127.0.0.1:56433`（绝不监听 `0.0.0.0`）。
- **Token 文件**：`%USERPROFILE%\.swarm-mcp\ax-bridge.token`（环境变量 `SWARM_MCP_HOME` 优先）。
  - 启动时若文件不存在或长度 `< 32`，生成 24 字节随机 hex（48 字符）原子写入，并设置仅当前用户可读（Windows ACL / `FileSecurity` 仅保留当前用户与 SYSTEM）。
- **鉴权规则**：
  - `GET /health` 免鉴权（供看板探活）；
  - 其余所有路由必须校验 `Authorization: Bearer <token>`（或 `X-Bridge-Token`），使用常量时间比对；不匹配返回 `401 {"ok": false, "error": "Unauthorized"}`。
- **请求体上限**：Header `<= 16 KB`，Body `<= 256 KB`，超限返回 `413 {"ok": false, "error": "payload_too_large"}`。

---

## 2. 必须实现的 6 个 HTTP 端点

### 2.1 `GET /health`（免鉴权）

供 `SwarmSupervisor` 与 Web 看板探活并发现运行中的 Gemini 实例。

```json
{
  "ok": true,
  "platform": "win32",
  "attached": true,
  "attached_instances": [
    {
      "pid": 12345,
      "app_name": "Gemini.exe",
      "localized_name": "Gemini",
      "bundle_path": "C:\\Program Files\\Google\\Gemini\\Gemini.exe",
      "frontmost": false,
      "open_conversation_id": "sidebar.conversation.xxx",
      "open_title": "【T01】..."
    }
  ]
}
```

### 2.2 `GET /sidebar`（鉴权）

Query 参数：`?allow_scroll=1&pid=12345`（均可选）。
默认 `allow_scroll=0` 时直接返回后台定时扫描维护的内存缓存（`<1ms` 零阻塞，缓存有效期 `<= 12s`）。

```json
{
  "ok": true,
  "cached": true,
  "gemini_pid": 12345,
  "sidebar_partial": false,
  "cache_age_ms": 420,
  "open_conversation_id": "sidebar.conversation.xxx",
  "open_conversation_title": "【T01】...",
  "user_interacting": false,
  "keyboard_active": false,
  "voice_active": false,
  "cursor_over_visible_window": false,
  "has_unsent_draft": false,
  "idle_seconds": 18.4,
  "input_guard_reason": "idle",
  "launcher_lock_active": false,
  "entries": [
    {
      "id": "sidebar.conversation.xxx",
      "title": "【T01】任务标题",
      "is_flagged": false,
      "is_error": false,
      "is_selected": true,
      "is_in_progress": true,
      "is_ready": false
    }
  ]
}
```

> **关键不变量**：`entry.id` 必须在会话生命周期内不可变（若 Windows UIA 暴露了 `AutomationId` 优先直接采用；若无，需设计稳定的会话标识符并确保不因标题截断而漂移）。

### 2.3 `POST /inspect-chat`（鉴权）

请求体：
```json
{
  "conversation_id": "sidebar.conversation.xxx",
  "title": "【T01】...",
  "force": false,
  "return_to_previous": true,
  "allow_scroll": true,
  "target_pid": 12345
}
```

响应体（`200`）：
```json
{
  "ok": true,
  "switched": true,
  "entry": { "id": "...", "title": "...", "is_flagged": false, "is_error": false, "is_selected": true, "is_in_progress": false, "is_ready": true },
  "is_streaming": false,
  "composer_draft_empty": true,
  "has_composer": true,
  "last_user_message": "...",
  "last_assistant_reply": "...",
  "error_banner": "",
  "hard_filter": null
}
```

- 用户正在交互（且 `force=false`）或开窗锁活跃：返回 `409 {"ok": false, "busy": "user_interacting", "error": "user_is_interacting"}`。
- 未找到会话：返回 `404 {"ok": false, "error": "conversation_not_found"}`。
- 显式传入 `conversation_id` 时，**严禁**退回按同名标题错配其他会话。

### 2.4 `POST /send-reply`（鉴权）

请求体：
```json
{
  "conversation_id": "sidebar.conversation.xxx",
  "title": "【T01】...",
  "text": "继续",
  "force": false,
  "return_to_previous": true,
  "dry_run": false,
  "target_pid": 12345
}
```

执行前必须强制通过 4 道安全校验（Fail-Closed）：
1. **文本安全门禁**（见第 3 节）：不通过返回 `400 {"ok": false, "error": "reply_text_blocked", "reason": "..."}`；
2. **非流式校验**：若 `is_streaming == true`，返回 `409 {"ok": false, "error": "already_streaming"}`；
3. **空草稿箱校验**：若用户输入框非空（`composer_draft_empty == false`），返回 `409 {"ok": false, "error": "composer_not_empty"}`，绝不覆盖用户未发送草稿；
4. **窗口标题/ID 复核**：切换后必须复核当前打开会话与目标一致，不符返回 `409 {"ok": false, "error": "window_title_mismatch"}`。

成功返回 `200`：
```json
{
  "ok": true,
  "sent": true,
  "note": "sent via UIA ValuePattern + InvokePattern",
  "entry": { "id": "...", "title": "..." }
}
```

### 2.5 `POST /clear-blue-dot`（鉴权）

请求体与 `/inspect-chat` 相同，点阅目标会话清除未读/就绪蓝点，必要时切回用户原会话。
成功返回 `200`：
```json
{
  "ok": true,
  "cleared": true,
  "entry": { "id": "...", "title": "..." },
  "is_streaming": false,
  "error_banner": "",
  "hard_filter": null
}
```

### 2.6 `POST /launch-workers`（鉴权）

`packages/swarm-orchestrator/src/launcher.js` 在 `win32` 下已自动优先向 `127.0.0.1:56433/launch-workers` 代理发包。

请求体：
```json
{
  "workers": [
    { "name": "worker-1", "prompt": "【T01】..." }
  ],
  "autoSend": true,
  "autoRename": false,
  "requireTaskMode": true,
  "returnToPreviousChat": true,
  "projectBasename": "my-repo",
  "projectPath": "C:\\Users\\me\\Projects\\my-repo",
  "ignoreKeyboardGuard": false,
  "dryRun": false,
  "targetPid": 12345
}
```

响应体（`200`）：
```json
{
  "ok": true,
  "code": "OK",
  "message": "Launched 1 worker(s).",
  "geminiPid": 12345,
  "geminiAppName": "Gemini.exe",
  "returnedToPreviousChat": true,
  "results": [
    {
      "name": "worker-1",
      "status": "submitted",
      "taskModeConfirmed": true,
      "connectedFolderDetected": true,
      "pasted": true,
      "submitted": true,
      "conversationId": "sidebar.conversation.yyy",
      "note": ""
    }
  ]
}
```

---

## 3. 安全防线（Fail-Closed，不可弱化）

1. **`BridgeSafetyGuard.validateReplyText`**（参考 `packages/ax-bridge/src/LocalBridgeServer.swift`）：
   - 长度上限 `600` 字符，空文本拒绝；
   - 硬拦截以下破坏性命令模式（除原有 POSIX/Git 黑名单外，增加 Windows 高危模式）：
     - POSIX / Git：`rm -rf`、`git reset --hard`、`git push --force` / `-f`、`git clean -f`、`git checkout --`、`git restore`、`git stash`、`sudo`、`mkfs`、`dd if=`、`shutdown`、`reboot`、`killall`
     - Windows 新增：`Remove-Item ... -Recurse -Force`、`rmdir /s`、`rd /s`、`del /s`、`format `、`diskpart`、`reg delete`、`Stop-Computer`、`Restart-Computer`、`taskkill /f`
2. **后台自动审批安全黑名单**（参考 `packages/ax-bridge/src/SafetyGuard.swift`）：
   - 支持 `blacklist_only`（默认）与 `strict` 双模式托盘热切换；
   - 永久跳过 `Always allow` / `始终允许`，仅处理单次确认；
   - 永久拦截含密码框（`IsPassword == true`）、凭据路径（`.ssh` / `.env` / `.aws` / `.git/hooks` / `../`）及破坏性命令的弹窗；
   - 默认启用 `1000~3800ms` 随机延迟与 `12 次/分钟` 频率上限；
   - 检测 `%USERPROFILE%\.swarm-mcp\external-supervisor.lease.json`（45s 内活跃时内置自动续跑让权给 Node.js `SwarmSupervisor`）。

---

## 4. 推荐技术栈

- **语言与框架**：C# / .NET 8（`net8.0-windows`，单文件发布 `dotnet publish -r win-x64 --self-contained`）
- **UIA 库**：`FlaUI.UIA3`（封装了现代 COM UIAutomation3，对 WebView2 / WinUI 3 / Electron 兼容性远优于旧版 `UIAutomationClient`）
- **常驻托盘**：`System.Windows.Forms.NotifyIcon`（与 macOS `MenuBarController.swift` 对等）
- **全局输入防打扰**：Win32 `GetLastInputInfo` 检测用户键盘/鼠标空闲时长，替代 macOS `CGEventSourceSecondsSinceLastEventType`
