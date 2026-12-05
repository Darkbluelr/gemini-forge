# 02 · 网络与代理配置/排障提示词（治本防断流 & 修图片上传）

> **为什么需要这份提示词？**  
> Gemini Desktop App 对代理极其敏感，常见问题有 4 个：  
> 1. **图片/附件无法上传（红框重试，`NSURLErrorDomain -1200`）+ OAuth Cookie 刷新失败（`curl 35`）**：根本原因通常是 `*.googleapis.com`（对话 gRPC）走了好节点，而 `*.google.com`（`push.clients6.google.com`、`accounts.google.com`）被分流规则指到了挂掉的节点或 `GLOBAL` 组，形成「分流脑裂」；  
> 2. **长思考 2~3 分钟突然断流（`iRPC code=14 → code=9` 会话永久损坏）**：通常是缺少 TCP Keep-Alive、节点 UDP 丢包触发 QUIC 断连，或 `url-test` / `load-balance` 后台静默切换节点；  
> 3. **TUN 与系统代理双重叠加**：导致单次 TLS 握手额外慢 `1.8s` 且更易掉线；  
> 4. **假 IP DNS 污染或回退异常**。
>
> **用法**：把下面整段提示词复制发给你的 AI 助手（Antigravity / Claude Code / Codex）。它会自动检测你本机正在用的代理软件（Clash Verge Rev / Mihomo / FlClash / Surge / Stash / Sing-box / 第三方 GUI 客户端）并给出或实施安全修复方案。

```markdown
请你帮我诊断并优化当前这台 macOS 上供 Gemini Desktop App（任务模式 / Task Mode）使用的代理网络配置，确保长流不断连、图片与附件上传 100% 秒通、低延迟稳定运行。

【绝对安全与隐私红线】
1. 严禁在终端输出或回复中打印我的任何代理订阅 URL、节点服务器地址/密码/UUID、Cookie、Token 或个人邮箱。
2. 任何修改配置操作前，必须先对原文件生成带时间戳的备份（`chmod 600`），并给出清晰回滚方式。
3. 未经我确认，不要修改我的 Wi-Fi DNS、系统根证书或第三方无关业务规则（例如你已针对其他服务或站点配置的自定义规则，请保持原样不动）。
4. 修改并重载/重启代理后，必须在 `finally` 兜底保证代理正常恢复运行，绝不能把我断在无网状态。

【第 1 步：只读全链路诊断（先查清现状，不要盲改）】
请依次执行只读检测并向我汇报结果：
1. 检测当前系统代理开关（`scutil --proxy`）、环境变量代理（脱敏）以及当前活跃 TUN 网卡（`netstat -rn -f inet | grep -E '198\.18|utun'`），确认是否存在「TUN + 系统代理双重叠加」。
2. 识别当前实际接管流量的代理进程与配置路径（如 Clash Verge Rev / Mihomo / FlClash / Surge / Sing-box / 其他基于 Mihomo 的客户端）。
3. 实测以下 6 个 Google 核心域名的 HTTPS/TLS 握手连通性与耗时（`--max-time 6`，仅输出 HTTP 状态码、`ssl_verify_result`、耗时）：
   - `upload.googleapis.com`（Google APIs 上传）
   - `content-push.googleapis.com`（内容推送）
   - `push.clients6.google.com`（**Gemini Desktop App 图片/文件 Scotty 上传核心端点**）
   - `clients6.google.com`（Google 客户端接口）
   - `accounts.google.com`（OAuth Cookie 每 50 分钟定时刷新）
   - `gemini.google.com`（Gemini 网页与资源）
4. 若本机存在 `~/Library/Caches/com.google.GeminiMacOS/Logs/diagnostic*.log`，顺带检查最近日志中是否存在 `NSURLErrorDomain code=-1200`、`curl code 35`、`iRPC.Error code=14`、`code=9` 或 `RegisterDevice failed`。

【第 2 步：对照 5 条黄金网络原则输出修改计划并征得我同意后落地】
参考本仓库 `templates/clash-mihomo-override.yaml` 的最佳实践，检查并修复以下 5 点：
1. **消除 `*.googleapis.com` 与 `*.google.com` 分流脑裂（最关键）**：
   - 核查自定义规则与策略组，确保 `google.com`、`gemini.google.com`、`accounts.google.com`、`push.clients6.google.com`、`googleapis.com`、`googleusercontent.com`、`gstatic.com`、`deepmind.google`、`antigravity.google` **全部指向同一个健康、手动固定的低延迟策略组（如 `SELECT`）**，绝不能一边指健康组、另一边指失效节点或 `GLOBAL`。
2. **仅留 TUN、关闭系统代理（避免双重代理）**：
   - 若同时开启了 TUN 和 macOS 系统代理（HTTP/HTTPS/SOCKS），建议关闭系统代理仅保留 TUN（保留 `mixed-port: 7890` 监听供少数显式走端口的 CLI 工具按需使用）。
3. **强制 TCP/HTTP2 长连接（拦截 Google QUIC UDP 443）**：
   - 为 Google / Gemini 相关域名添加 `AND,((NETWORK,UDP),(DST-PORT,443),(DOMAIN-SUFFIX,...)),REJECT`，防止节点 UDP 丢包导致流式生成中断（`iRPC code=14`）。
4. **开启长连接保活**：
   - 开启 `keep-alive-interval: 15`、`unified-delay: true`、`tcp-concurrent: true`，防止模型沉默思考 2~3 分钟被中间 NAT 掐断连接。
5. **手动固定单一稳定低延迟节点（< 500ms）**：
   - 检查 Google/AI 策略组是否挂在短周期 `url-test` 或 `load-balance` 上；如果是，改为手动固定（`select`）最稳的低延迟节点，避免后台切节点瞬间把所有正在跑的 Gemini 任务流整批打断。

【第 3 步：修改后实测验收】
- 应用配置并等待代理完全就绪后，重新执行第 1 步的 6 域名 TLS 探测，必须看到 **6/6 全部 `ssl=0`、非 `http=000` 且单次耗时 `< 1.5s`**。
- 给出精确的「改动前 vs 改动后」对比表，以及备份文件路径和一键回滚说明。
```
