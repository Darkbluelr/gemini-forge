import Foundation
import AppKit

// ============================================================================
// MARK: - 安全护栏常量（硬编码底层红线 + 分级白名单默认值）
// ============================================================================

/// L1：硬编码禁止自动点击的系统安全/权限/高危进程（不可通过配置绕过）
let FORBIDDEN_SYSTEM_PROCESSES: Set<String> = [
    "securityagent",
    "coreservicesuiagent",
    "usernotificationcenter",
    "system settings",
    "system preferences",
    "系统设置",
    "系统偏好设置",
    "keychain access",
    "钥匙串访问",
    "disk utility",
    "磁盘工具",
    "finder",
    "访达",
    "installer",
    "安装器",
    "loginwindow",
    "localauthenticationuiagent",
    "authagent",
    "osascript",
    "1password",
    "bitwarden",
    "keepassxc"
]

let FORBIDDEN_BUTTON_SUBROLES: Set<String> = [
    "AXCloseButton",
    "AXDeleteButton",
    "AXMinimizeButton",
    "AXFullScreenButton",
    "AXZoomButton"
]

let DIRECT_BUTTON_ROLES: Set<String> = [
    "AXButton",
    "AXPopUpButton",
    "AXMenuButton"
]

let FLEX_CLICKABLE_ROLES: Set<String> = [
    "AXButton",
    "AXPopUpButton",
    "AXMenuButton",
    "AXGroup",
    "AXStaticText"
]

/// L3a：高危关键词（按钮自身或非代码卡片正文命中即硬拦截，不区分大小写；精准动作词组避免误伤普通对话或文档）
let DANGEROUS_KEYWORDS: [String] = [
    // 1. 文件与磁盘破坏性操作（裸命令词 rmdir/unlink/shred 由下方词边界正则精确匹配）
    "rm -rf", "rm -fr", "rm -r /",
    "mkfs", "dd if=", "diskutil erase",
    "chmod -r 777", "chmod 777", "chown -r",

    // 2. Git 不可逆操作
    "push --force", "push -f", "reset --hard",
    "clean -fd", "clean -fdx", "branch -d", "checkout -- .",

    // 3. 提权与敏感凭据（系统只读路径如 /etc/ssl/cert.pem 不误拦；真正敏感系统文件与修改系统目录由路径规则和正则精准拦截）
    "sudo ",
    ".ssh", "id_rsa", "id_ed25519", ".env",
    "keychain",

    // 4. 远程脚本执行与危险网络行为
    "| sh", "| bash", "| zsh", "curl ", "wget ",
    "nc -e", "eval(", "base64 -d", "base64 --decode",

    // 5. Gemini App 关联的个人应用（防误点外发/删数据，精准匹配避免误伤代码里的普通变量名如 Swarm Messages）
    "gmail", "send_email", "send email", "发送邮件",
    "google calendar", "apple calendar", "delete_event", "create_event", "删除日程",
    "apple messages", "send message", "send_message", "messages app",
    "apple contacts", "google contacts", "删除联系人",
    "永久删除", "delete all",

    // 6. 补充不可逆销毁 / 资金动作 / 权限动作 / 脚本删除 / 生产发布动作
    "彻底删除", "全部删除", "删除所有", "清空废纸篓", "抹掉",
    "格式化磁盘", "格式化硬盘", "格式化分区",
    "不可撤销", "无法恢复", "不可恢复", "重置为出厂", "强制删除",
    "permanently delete", "delete permanently", "erase all", "erase disk",
    "format disk", "factory reset",
    "this action is irreversible", "this operation is irreversible",
    "action is irreversible", "operation is irreversible", "change is irreversible",
    "irreversible action", "irreversible change", "irreversible operation",
    "irreversibly delete", "permanently and irreversibly",
    "cannot be undone", "can't be undone",
    "wipe disk", "purge all",
    "shutil.rmtree", "os.remove(", "os.unlink(", "fs.rmsync", "fs.unlinksync",
    "立即支付", "确认支付", "确认付款", "立即付款", "确认转账", "发起转账", "确认扣款", "确认扣费", "立即购买",
    "pay now", "confirm payment", "confirm purchase", "complete purchase", "confirm checkout", "proceed to checkout", "wire transfer", "transfer funds",
    "管理员密码", "输入密码", "授予管理员", "完全磁盘访问", "辅助功能权限",
    "钥匙串", "导出私钥", "上传私钥", "发送私钥", "助记词", "root 权限", "禁用 sip",
    "administrator password", "enter password", "sudo password", "full disk access",
    "private key", "seed phrase", "export private key", "grant admin", "root access", "disable sip",
    "发布到生产", "部署到生产", "连接生产数据库", "删线上", "清空线上", "强制推送",
    "deploy to prod", "deploy to production", "production database", "force push",

    // 7. Gemini 高危确认卡硬拦截（防止自动点击器替用户点破 Gemini 自身的安全/目录围栏）
    "all files and folders on this mac", "files anywhere on your mac",
    "要允许 gemini 使用此 mac 上的所有文件和文件夹", "在 mac 上的任何位置读取、创建、修改、移动和删除文件",
    "important system folder", "重要系统文件夹",
    "allow gemini to see and control", "allow gemini to access files in",
    "要允许 gemini 为完成任务而查看和控制", "要允许 gemini 访问", "要授予 gemini 对", "要授予对", "要允许访问",
    "system settings", "系统设置",
    "allow background items", "允许运行后台项", "allow full file access",
    "work with all apps on your mac", "使用 mac 上的所有应用",
    "screen & system audio recording", "录屏与系统录音",
    "submit a form", "buy something", "submits the form", "upload these files",
    "proceed anyway (unsafe)", "download this file", "download a file to your downloads",
    "shop and buy", "buy automatically",
    "提交表单", "购买商品", "将这些文件上传到", "仍然继续（不安全）",
    "要下载此文件", "要下载文件", "帮你选购商品", "自动购买",
    "sharing sensitive info", "personal intelligence", "security and privacy risks",
    "review actions and info you may consider sensitive",
    "creating an online account", "accepting legal terms", "modifying sensitive information",
    "分享敏感信息", "个性化智能服务", "安全和隐私风险",
    "查看你可能认为敏感的操作和信息", "为你创建在线账号", "代表你接受法律条款", "修改与你相关的敏感信息",
    "apple mail", "apple notes", "send this message",
    "remove connected folder", "quit gemini",
    "are you sure you want to log out", "are you sure you want to switch accounts",
    "take over task from remote computer",
    "apple 的\"信息\"", "通过\"信息\"应用发送消息", "移除关联的文件夹",
    "要退出 gemini", "确定要退出吗？此操作会重启应用", "确定要切换账号吗？此操作会重启应用"
]

/// L3b：高危命令与破坏性操作正则（大小写不敏感）
let DANGEROUS_REGEX_PATTERNS: [(name: String, pattern: String)] = [
    ("rm recursive/force delete", #"(?i)\brm\s+((-[a-z]*[rf][a-z]*\b|--recursive\b|--force\b)\s*)+"#),
    ("rmdir/unlink/shred delete", #"(?i)\b(rmdir|unlink|shred)\s+\S+"#),
    ("sudo/su privilege escalation", #"(?i)(?:^|[^a-z0-9_])(sudo|su)\s+"#),
    ("disk/filesystem wipe", #"(?i)\b(mkfs|diskutil\s+erase|dd\s+if=|fdisk|newfs|csrutil|nvram)\b"#),
    ("dangerous permission change", #"(?i)\b(chmod\s+(-[a-z]*r[a-z]*\s+)?(777|000)|chown\s+-[a-z]*r)"#),
    ("pipe to shell", #"(?i)\|\s*(ba|z|da)?sh\b"#),
    ("destructive git command", #"(?i)\bgit\s+(reset\s+--hard|push\b|clean\s+-[a-z]*f|branch\s+-[dD]\b|checkout\s+--\s+\.)"#),
    ("external publish / infra destroy", #"(?i)\b((npm|pnpm|yarn|cargo)\s+publish|twine\s+upload|docker\s+push|kubectl\s+delete|terraform\s+destroy)\b"#),
    ("destructive SQL / Redis", #"(?i)\b(drop\s+(table|database|schema)|truncate\s+table|delete\s+from\b|flushall|flushdb)\b"#),
    ("find/rsync destructive delete", #"(?i)\b(find\b[^;\n]*\s(-delete|-exec\s+rm)|rsync\b[^;\n]*--delete)\b"#),
    ("system power / killall", #"(?i)\b(shutdown|reboot|halt|killall|pkill\s+-9|launchctl\s+(unload|bootout))\b"#),
    ("overwrite device node", #"(?i)>\s*/dev/(sd|disk|rdisk|nvme)"#),
    ("modify system directory", #"(?i)(?:>>?\s*|\b(?:rm|mv|cp|tee|chmod|chown|install|ln)\b[^;\n|&]*\s+)(?:/etc/|/system/|/library/)"#),
    ("macos keychain security cli", #"(?i)(?:^|[\s;|&`(])(?:/usr/bin/)?security\s+(?:dump-keychain|find-(?:generic|internet)-password|add-(?:generic|internet)-password|delete-(?:generic|internet)-password|unlock-keychain|lock-keychain|set-keychain-password|export\b|import\b)"#)
]

/// 始终禁止触碰（含读取与写入）的敏感路径片段（豁免 /etc/ssl/cert.pem 等 macOS 标准只读开发路径）
let FORBIDDEN_PATH_FRAGMENTS: [String] = [
    "/.ssh", "/.aws", "/.gnupg", "/.kube", "/.netrc",
    "/library/keychains", "/library/launchagents", "/library/launchdaemons",
    "/library/messages", "/library/mail", "/library/cookies", "/library/safari",
    "/.git/hooks", "/.env", "/id_rsa", "/id_ed25519",
    "/etc/sudoers", "/etc/passwd", "/etc/shadow", "/etc/master.passwd", "/etc/hosts", "/etc/ssh"
]

/// 仅对文件写入类工具禁止的目标系统目录前缀（读取/环境变量引用如 SSL_CERT_FILE="/etc/ssl/cert.pem" 不拦截）
let FORBIDDEN_WRITE_SYSTEM_PREFIXES: [String] = [
    "/etc/", "/system/", "/library/"
]

/// 监听模式下遍历剪枝
let PRUNE_ROLES_IN_WATCH_MODE: Set<String> = [
    "AXImage",
    "AXScrollBar",
    "AXSplitter",
    "AXTextField",
    "AXMenuBar",
    "AXMenuBarItem",
    "AXCheckBox",
    "AXRadioButton",
    "AXSlider",
    "AXProgressIndicator",
    "AXBusyIndicator",
    "AXValueIndicator",
    "AXIncrementor",
    "AXColorWell"
]

// ============================================================================
// MARK: - 文本解码与卡片结构化解析工具（防御 \Uxxxx 转义绕过与隐藏截断参数）
// ============================================================================

enum TextAnalyzer {
    /// 解码 Objective-C NSDictionary 的 \Uxxxx 与 JSON 的 \uXXXX Unicode 转义及常见转义符
    static func decodeUnicodeEscapes(_ input: String) -> String {
        guard input.contains("\\") else { return input }
        var output = ""
        output.reserveCapacity(input.count)
        let scalars = Array(input.unicodeScalars)
        var i = 0
        while i < scalars.count {
            if scalars[i] == "\\", i + 1 < scalars.count {
                let next = scalars[i + 1]
                if (next == "u" || next == "U"), i + 5 < scalars.count {
                    let hexChars = String(scalars[(i + 2)...(i + 5)].map { Character($0) })
                    if let codeUnit = UInt16(hexChars, radix: 16) {
                        // 处理 UTF-16 代理对（如 emoji 等高位字符）
                        if (0xD800...0xDBFF).contains(codeUnit),
                           i + 11 < scalars.count,
                           scalars[i + 6] == "\\",
                           (scalars[i + 7] == "u" || scalars[i + 7] == "U") {
                            let lowHex = String(scalars[(i + 8)...(i + 11)].map { Character($0) })
                            if let lowUnit = UInt16(lowHex, radix: 16),
                               (0xDC00...0xDFFF).contains(lowUnit) {
                                let combined = 0x10000 + ((UInt32(codeUnit - 0xD800) << 10) | UInt32(lowUnit - 0xDC00))
                                if let scalar = UnicodeScalar(combined) {
                                    output.unicodeScalars.append(scalar)
                                    i += 12
                                    continue
                                }
                            }
                        }
                        if let scalar = UnicodeScalar(codeUnit) {
                            output.unicodeScalars.append(scalar)
                            i += 6
                            continue
                        }
                    }
                } else if next == "/" {
                    output.append("/")
                    i += 2
                    continue
                } else if next == "t" {
                    output.append(" ")
                    i += 2
                    continue
                } else if next == "n" || next == "r" {
                    output.append("\n")
                    i += 2
                    continue
                } else if next == "\"" {
                    output.append("\"")
                    i += 2
                    continue
                }
            }
            output.unicodeScalars.append(scalars[i])
            i += 1
        }
        return output
    }

    /// 从 Gemini / 通用审批卡片文本中提取结构化工具名（支持中英文官方模板，如 "Run Swarm Join?" / "要运行“Swarm Join”吗？" / "Run Command" / "运行命令"）
    static func extractToolName(from text: String) -> String? {
        let normalized = SecurityPolicy.normalizeQuotes(text)
        let patterns = [
            // 中文 MCP / 本地工具运行确认卡: 要运行“%@”吗？
            #"要运行["「]([^"」]{1,80})["」]吗"#,
            // 英文 MCP / 本地工具运行确认卡 (MCPConfirmationRunToolTitleFormat): Run %@? 或 Run "%@"?
            #"(?im)(?:^|\n)\s*Run\s+["']?([^"'?\n|]{1,80}?)["']?\s*\?"#,
            // 英文通用执行正文: Allow Gemini to run X on your machine
            #"(?i)Allow\s+\S+\s+to\s+run\s+["']?([^"'?\n|]{1,80}?)["']?\s+on\s+your\s+machine"#,
            // 中文通用执行正文: 允许 Gemini 在你的设备上运行 X 吗
            #"允许\s*\S+\s*在(?:你的)?设备上运行["「]?([^"」？?\n|]{1,80}?)["」]?吗"#,
            // 英文/中文工具授权卡 (InlineConfirmationToolAuthorizationTitleFormat): Allow Gemini to use %@? / 要允许 Gemini 使用“%@”吗？
            #"(?im)(?:^|\n)\s*Allow\s+Gemini\s+to\s+use\s+["']?([^"'?\n|]{1,80}?)["']?\s*\?"#,
            #"要允许\s*Gemini\s*使用["「]([^"」]{1,80})["」]吗"#,
            // 英文/中文应用工具卡 (MessagesConfirmationUseToolTitleFormat): Use %@? / 要使用“%@”吗？
            #"(?im)(?:^|\n)\s*Use\s+["']?([^"'?\n|]{1,80}?)["']?\s*\?"#,
            #"要使用["「]([^"」]{1,80})["」]吗"#,
            // 通用兜底: Allow running "..." / Run tool "..." / 运行工具“...”
            #"(?i)Allow\s+running\s+["']([^"']{1,80})["']"#,
            #"(?i)Run\s+tool\s+["']([^"']{1,80})["']"#,
            #"运行工具["「]([^"」]{1,80})["」]"#
        ]
        let nsRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        for p in patterns {
            guard let rx = try? NSRegularExpression(pattern: p, options: []),
                  let m = rx.firstMatch(in: normalized, options: [], range: nsRange),
                  m.numberOfRanges >= 2,
                  let r = Range(m.range(at: 1), in: normalized) else { continue }
            let name = String(normalized[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }

        // Gemini 原生内嵌「运行命令 / Run Command」卡片 (InlineConfirmationRunCommandTitle)
        let lines = normalized
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if lines.contains(where: { $0.caseInsensitiveCompare("Run Command") == .orderedSame || $0 == "运行命令" }) {
            return "Run Command"
        }

        return nil
    }

    /// 提取文本中的所有文件系统绝对路径或 ~/ 路径（用于写入与命令越界校验）
    static func extractFilesystemPaths(from text: String) -> [String] {
        let pattern = #"(?:~/(?:[^\s"'`<>|;,)\]}]+)|/(?:Users|Volumes|tmp|private|etc|System|Library|var|opt|usr|bin|sbin|Applications|root)(?:/[^\s"'`<>|;,)\]}]*)?)"#
        guard let rx = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var results: [String] = []
        var seen = Set<String>()
        for match in rx.matches(in: text, options: [], range: range) {
            if let r = Range(match.range, in: text) {
                var candidate = String(text[r])
                while let last = candidate.last, ".,;:!?)】」。，、".contains(last) {
                    candidate.removeLast()
                }
                if !candidate.isEmpty && !seen.contains(candidate) {
                    seen.insert(candidate)
                    results.append(candidate)
                }
            }
        }
        return results
    }

    /// 从命令执行类卡片的 Details 中提取命令文本（支持 MCP `command:` 键值与 Gemini 原生 Run Command / 运行命令 卡片）
    static func extractCommandPayload(from details: String) -> String? {
        let normalized = SecurityPolicy.normalizeQuotes(details)
        let patterns = [
            #"(?i)(?:\b(?:command|cmd|command_line|commandline)|命令)\s*[:=：]\s*"([^"]+)"#,
            #"(?i)(?:\b(?:command|cmd|command_line|commandline)|命令)\s*[:=：]\s*([^\n|]+)"#
        ]
        let nsRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        for p in patterns {
            guard let rx = try? NSRegularExpression(pattern: p, options: []),
                  let m = rx.firstMatch(in: normalized, options: [], range: nsRange),
                  m.numberOfRanges >= 2,
                  let r = Range(m.range(at: 1), in: normalized) else { continue }
            let cmd = String(normalized[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cmd.isEmpty { return cmd }
        }

        // Gemini 原生内嵌「Run Command / 运行命令」卡片（命令行直接作为独立文本行展示，不含 `command:` 前缀）
        let lines = normalized
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let isNativeRunCommandCard = lines.contains {
            $0.caseInsensitiveCompare("Run Command") == .orderedSame || $0 == "运行命令"
        }
        if isNativeRunCommandCard {
            var candidates: [String] = []
            for line in lines {
                let low = line.lowercased()
                if low == "run command" || line == "运行命令" ||
                   low == "command" || line == "命令" ||
                   low == "details" || line == "详情" ||
                   low == "show details" || low == "hide details" ||
                   low == "review risks" || line == "查看相关风险" || line == "了解相关风险" ||
                   SafetyGuard.isCommandCardDisclaimerLine(line) ||
                   low.hasPrefix("allow gemini") || line.hasPrefix("允许 Gemini") || line.hasPrefix("要允许 Gemini") ||
                   low.hasPrefix("let gemini") || line.hasPrefix("要让 Gemini") ||
                   low.hasPrefix("working directory") || low.hasPrefix("cwd") || line.hasPrefix("工作目录") ||
                   low.hasPrefix("in ") && line.contains("/") ||
                   line.hasPrefix("/") && !line.contains(" ") {
                    continue
                }
                var cleaned = line
                if cleaned.hasPrefix("$ ") {
                    cleaned = String(cleaned.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                }
                if !cleaned.isEmpty {
                    candidates.append(cleaned)
                }
            }
            if !candidates.isEmpty {
                // 若存在多行候选命令，用 \n 拼接交由 validateSafeCommand 自动 Fail-Closed 拦截多行脚本
                return candidates.joined(separator: "\n")
            }
        }
        return nil
    }
}

// ============================================================================
// MARK: - 分级安全审查引擎（Claude Code 风格 Default-Deny + 51 项高危硬拦截）
// ============================================================================

struct SafetyDecision {
    let allowed: Bool
    let reason: String
    let tier: String
}

final class SafetyGuard {
    private let compiledRegexes: [(name: String, regex: NSRegularExpression)]
    private let allDangerousKeywords: [String]
    private let config: Config
    private let policy: SecurityPolicy

    init(config: Config) {
        self.config = config
        self.policy = config.policy
        self.allDangerousKeywords = DANGEROUS_KEYWORDS + config.extraDangerousKeywords
        self.compiledRegexes = DANGEROUS_REGEX_PATTERNS.compactMap { item in
            guard let rx = try? NSRegularExpression(pattern: item.pattern, options: []) else {
                return nil
            }
            return (item.name, rx)
        }
    }

    static func looksLikeWriteTool(_ toolName: String) -> Bool {
        let low = SecurityPolicy.normalizeToolKey(toolName)
        let writeHints = [
            "write", "edit", "apply", "patch", "replace", "create",
            "move", "save", "insert", "rename", "modify",
            "checkpoint manage", "worktree manage", "connect folders"
        ]
        return writeHints.contains { low.contains($0) }
    }

    static func looksLikeReadOnlyTool(_ toolName: String) -> Bool {
        let low = SecurityPolicy.normalizeToolKey(toolName)
        let exactOrPrefixHints = [
            "read ", "view ", "list ", "find ", "search", "grep", "get ",
            "file info", "command status", "git status", "git diff", "git log", "git show", "git branch",
            "swarm ", "task ", "note ", "message send", "file lock",
            "activate project", "onboarding", "initial instructions",
            "resolve library", "query docs", "next task", "project bootstrap",
            "checkpoint list", "service inspect", "worktree inspect",
            "analyze project", "complexity report"
        ]
        return exactOrPrefixHints.contains { low == $0.trimmingCharacters(in: .whitespaces) || low.hasPrefix($0) }
    }

    static func isForbiddenProcess(_ app: NSRunningApplication) -> Bool {
        let candidates = [
            app.localizedName ?? "",
            app.bundleIdentifier ?? "",
            app.executableURL?.lastPathComponent ?? ""
        ].map { $0.lowercased() }

        for c in candidates where !c.isEmpty {
            if FORBIDDEN_SYSTEM_PROCESSES.contains(c) { return true }
            if c.hasPrefix("com.apple.security") ||
               c.hasPrefix("com.apple.systempreferences") ||
               c.hasPrefix("com.apple.systemsettings") {
                return true
            }
        }
        return false
    }

    func evaluate(
        app: NSRunningApplication,
        button: AXUIElement,
        matchedTitle: String,
        context: ParentContext
    ) -> SafetyDecision {
        // L1：系统高危进程硬拦截
        if SafetyGuard.isForbiddenProcess(app) {
            return SafetyDecision(allowed: false, reason: "命中系统高危进程黑名单: \(app.localizedName ?? "unknown")", tier: "L1-Process")
        }

        // L2：按钮角色、子角色、可用性、AXPress 与密码框检查
        let r = AXHelper.role(button)
        if !FLEX_CLICKABLE_ROLES.contains(r) {
            return SafetyDecision(allowed: false, reason: "元素角色不在可点击白名单内（实际: \(r)）", tier: "L2-Role")
        }

        let sr = AXHelper.subrole(button)
        if FORBIDDEN_BUTTON_SUBROLES.contains(sr) {
            return SafetyDecision(allowed: false, reason: "命中禁止点击的子角色: \(sr)", tier: "L2-Subrole")
        }

        if !AXHelper.isEnabled(button) {
            return SafetyDecision(allowed: false, reason: "按钮处于禁用状态 (AXEnabled=false)", tier: "L2-Disabled")
        }

        let actions = AXHelper.actionNames(button)
        if !actions.contains(kAXPressAction as String) {
            return SafetyDecision(allowed: false, reason: "元素不支持 AXPress（当前支持: \(actions.joined(separator: ","))）", tier: "L2-Action")
        }

        if context.hasSecureField {
            return SafetyDecision(allowed: false, reason: "父容器包含密码输入框 (AXSecureTextField)，禁止自动点击", tier: "L2-Password")
        }

        // L2b：非审批 UI 控件结构化过滤（严禁误点工具栏按钮、对话轮次导航胶囊、消息折叠头或模型选择器）
        let rawTitleAttr = AXHelper.title(button)
        let rawDescAttr = AXHelper.desc(button)
        let buttonId = AXHelper.identifier(button)
        let lowButtonId = buttonId.lowercased()
        if lowButtonId == "more_button" ||
           lowButtonId == "mic_button" ||
           lowButtonId == "copy-button" ||
           lowButtonId == "newnotebookrow" ||
           lowButtonId == "tab_stop_model_selector" ||
           lowButtonId.hasPrefix("thumb-") ||
           lowButtonId.hasPrefix("sidebar") ||
           lowButtonId.contains("usermessage") {
            return SafetyDecision(allowed: false, reason: "非审批界面控件 (\(buttonId))，已跳过", tier: "L2-NonApprovalUI")
        }

        if context.insideToolbar ||
           context.insideTurnNavigation ||
           actions.contains(where: { $0.contains("Toolbar") || $0.contains("工具栏") }) {
            return SafetyDecision(allowed: false, reason: "位于工具栏或轮次导航区域，禁止自动点击", tier: "L2-Toolbar")
        }

        // L2c：严禁自动提交用户正在填写的输入框弹窗（如「重命名此对话」「新建笔记本」）
        if context.toolName == nil {
            let lowCardForDialog = SecurityPolicy.normalizeQuotes(context.decodedCardText).lowercased()
            let isUserFormDialog = context.hasEditableTextField ||
                lowCardForDialog.contains("重命名此对话") ||
                lowCardForDialog.contains("rename this chat") ||
                lowCardForDialog.contains("rename conversation") ||
                lowCardForDialog.contains("新建笔记本") ||
                lowCardForDialog.contains("new notebook")
            if isUserFormDialog {
                return SafetyDecision(allowed: false, reason: "用户输入表单弹窗，禁止自动提交", tier: "L2-NonApprovalUI")
            }
        }

        if app.bundleIdentifier == "com.google.GeminiMacOS" {
            let normalizedCard = SecurityPolicy.normalizeQuotes(context.decodedCardText).lowercased()
            let matchesKnownPromptCard = policy.autoAllowPromptCards.contains { normalizedCard.contains($0) }
            let isGenuineGeminiConfirmationButton =
                buttonId.hasPrefix("tab_stop_") ||
                AXHelper.hasShortcutSuffix(rawDescAttr) ||
                AXHelper.hasShortcutSuffix(rawTitleAttr) ||
                context.insideDialogOrSheet ||
                context.toolName != nil ||
                context.hasSiblingCancelOrSecondaryButton ||
                matchesKnownPromptCard
            if !isGenuineGeminiConfirmationButton {
                return SafetyDecision(allowed: false, reason: "非确认卡片按钮，已跳过", tier: "L2-NonApprovalUI")
            }
        }

        // L3a：按钮自身全部属性危险扫描
        let selfBlob = [
            matchedTitle,
            rawTitleAttr,
            rawDescAttr,
            AXHelper.help(button),
            buttonId
        ].joined(separator: " ")

        if let hit = matchDanger(in: selfBlob) {
            return SafetyDecision(allowed: false, reason: "按钮自身属性命中危险规则 [\(hit)]", tier: "L3-ButtonDanger")
        }

        // L3b：盲弹窗保护
        if context.nonButtonText.isEmpty && !config.allowEmptyContext {
            return SafetyDecision(
                allowed: false,
                reason: "父容器无可读说明文本，盲弹窗保护已拦截",
                tier: "L3-EmptyContext"
            )
        }

        // L3d（前置）：明确的危险工具黑名单（个人应用/删文件/AppleScript/浏览器自动提交等，所有模式一律拦截）
        if let rawToolName = context.toolName {
            let toolKey = SecurityPolicy.normalizeToolKey(rawToolName)
            if policy.alwaysBlockTools.contains(toolKey) {
                return SafetyDecision(allowed: false, reason: "「\(rawToolName)」属于高危或隐私工具，已拦截", tier: "Tier3-Blocked")
            }
        }

        // 语义隔离：区分「代码编辑/只读工具」与「命令执行/未知工具/系统提示卡」
        // 避免把代码 diff 正文（如 explanation_builder.py 中的变量名/注释 secret、rm -rf、os.remove）误判成正在执行的危险命令！
        let parsedToolKey = context.toolName.map { SecurityPolicy.normalizeToolKey($0) }
        let isCodeEditTool: Bool = {
            guard let raw = context.toolName, let k = parsedToolKey else { return false }
            if policy.commandExecTools.contains(k) { return false }
            if policy.workspaceWriteTools.contains(k) { return true }
            if policy.autoAllowTools.contains(k) { return false }
            return SafetyGuard.looksLikeWriteTool(raw)
        }()
        let isReadOnlyTool: Bool = {
            guard let raw = context.toolName, let k = parsedToolKey else { return false }
            if isCodeEditTool || policy.commandExecTools.contains(k) { return false }
            return policy.autoAllowTools.contains(k) || SafetyGuard.looksLikeReadOnlyTool(raw)
        }()

        if isCodeEditTool || isReadOnlyTool {
            // 先剥离 search/replace/content/new_text/old_text 等源码文本值（在展开 \n 前剥离），防止源码字面量误触路径或校验命令规则
            let metaOnlyText = TextAnalyzer.decodeUnicodeEscapes(SafetyGuard.stripCodePayloadValues(from: context.rawCardText))
            // 仅对明确的路径字段检查敏感系统/凭据路径与 ../ 穿越（写入类工具额外禁止写入 /etc/ /System/ /Library/）
            if let badPath = findSensitivePathInPathFields(in: metaOnlyText, blockSystemWriteDirs: isCodeEditTool) {
                return SafetyDecision(allowed: false, reason: "目标路径涉及敏感目录或密钥文件 [\(badPath)]", tier: "L3-SensitivePath")
            }
            if let relViolation = validateRelativePaths(in: metaOnlyText) {
                return SafetyDecision(allowed: false, reason: relViolation, tier: "L3-PathTraversal")
            }
            // 若编辑工具附带 Verify / command / cmd 执行字段（如 Atomic Apply And Verify），对该执行字段做完整危险命令扫描
            if isCodeEditTool {
                for cmdField in extractVerifyOrCommandFields(from: metaOnlyText) {
                    if let hit = matchDanger(in: cmdField) {
                        return SafetyDecision(allowed: false, reason: "校验命令命中高危规则 [\(hit)]", tier: "L3-CardDanger")
                    }
                    let inlineScriptPattern = #"(?i)\b(python3?|node|perl|ruby|php|bash|zsh|sh|osascript)\s+-[a-z]*[ce]\b"#
                    if cmdField.range(of: inlineScriptPattern, options: .regularExpression) != nil {
                        return SafetyDecision(allowed: false, reason: "校验命令包含内联脚本参数 (-c/-e)", tier: "L3-InlineScript")
                    }
                }
            }
        } else {
            // 命令执行工具 / 未知工具 / Gemini 系统提示卡：对整张卡片正文执行全量高危关键词 + 正则 + 敏感路径扫描
            if let hit = evaluateCardDanger(
                cardText: context.decodedCardText,
                toolName: context.toolName,
                appearsTruncated: context.appearsTruncated
            ) {
                return SafetyDecision(allowed: false, reason: "命中高危操作规则 [\(hit)]", tier: "L3-CardDanger")
            }
            if let badPath = findSensitivePathViolation(in: context.decodedCardText) {
                return SafetyDecision(allowed: false, reason: "涉及敏感系统或密钥路径 [\(badPath)]", tier: "L3-SensitivePath")
            }
            if let relViolation = validateRelativePaths(in: context.decodedCardText) {
                return SafetyDecision(allowed: false, reason: relViolation, tier: "L3-PathTraversal")
            }
        }

        // 可选全局上下文关键词白名单
        if !config.requiredContextKeywords.isEmpty {
            let lowerCtx = context.decodedCardText.lowercased()
            let hitWhitelist = config.requiredContextKeywords.contains { lowerCtx.contains($0.lowercased()) }
            if !hitWhitelist {
                return SafetyDecision(allowed: false, reason: "未命中必填上下文关键词 \(config.requiredContextKeywords)", tier: "L4-ContextWhitelist")
            }
        }

        // L3f：命令行执行卡片专项防线（禁止折叠隐藏命令 + 禁止 -c/-e 内联脚本绕过，所有模式一律生效）
        if let rawToolName = context.toolName,
           policy.commandExecTools.contains(SecurityPolicy.normalizeToolKey(rawToolName)) {
            if policy.blockTruncatedForRiskyTools && context.appearsTruncated {
                return SafetyDecision(allowed: false, reason: "命令内容被折叠或截断，无法检查安全性", tier: "L3-HiddenCommand")
            }
            if let cmd = TextAnalyzer.extractCommandPayload(from: context.decodedCardText) {
                let inlineScriptPattern = #"(?i)\b(python3?|node|perl|ruby|php|bash|zsh|sh|osascript)\s+-[a-z]*[ce]\b"#
                if cmd.range(of: inlineScriptPattern, options: .regularExpression) != nil {
                    return SafetyDecision(allowed: false, reason: "包含内联脚本执行参数 (-c/-e)", tier: "L3-InlineScript")
                }
            }
        }

        // 默认模式（blacklist_only）：过完以上全部高危防线即自动放行，无需每装一个新 MCP 都手动登记！
        if policy.mode.lowercased() != "allowlist_tiered" {
            return SafetyDecision(allowed: true, reason: "OK (未命中危险规则，自动放行)", tier: "DefaultAllow")
        }

        // L4（仅在用户手动开启严格模式 allowlist_tiered 时生效）：只放行已登记工具
        guard let rawToolName = context.toolName else {
            // 先检查是否命中安全的非工具类系统确认提示卡（如 "Backup can't be completed"）
            let normalizedCard = SecurityPolicy.normalizeQuotes(context.decodedCardText).lowercased()
            if let hitPrompt = policy.autoAllowPromptCards.first(where: { normalizedCard.contains($0) }) {
                return SafetyDecision(allowed: true, reason: "OK (安全系统提示卡: \(hitPrompt))", tier: "Tier0-SafePromptCard")
            }
            if policy.blockUnknownTools {
                return SafetyDecision(allowed: false, reason: "严格模式已开启：未识别操作类型，需你确认", tier: "L4-UnknownTool")
            }
            return SafetyDecision(allowed: true, reason: "OK (unparsed tool allowed by config)", tier: "L4-Fallback")
        }

        let toolKey = SecurityPolicy.normalizeToolKey(rawToolName)

        // Tier 0：只读与协作类已知工具
        if policy.autoAllowTools.contains(toolKey) {
            return SafetyDecision(allowed: true, reason: "OK (安全只读/协作工具: \(rawToolName))", tier: "Tier0-AutoAllow")
        }

        // Tier 1（严格模式）：已登记的代码修改工具（仅拦截真实折叠隐藏的面板，大文件不误判为截断）
        if policy.workspaceWriteTools.contains(toolKey) {
            if policy.blockTruncatedForRiskyTools && context.hasCollapsedDisclosure {
                return SafetyDecision(allowed: false, reason: "修改详情处于折叠状态，已拦截", tier: "Tier1-Truncated")
            }
            return SafetyDecision(allowed: true, reason: "OK (已信任修改工具: \(rawToolName))", tier: "Tier1-WorkspaceWrite")
        }

        // Tier 2：命令执行类工具（严格安全命令前缀白名单 + 禁用 Shell 复合元字符 + 禁止截断）
        if policy.commandExecTools.contains(toolKey) {
            if policy.blockTruncatedForRiskyTools && context.appearsTruncated {
                return SafetyDecision(allowed: false, reason: "命令工具「\(rawToolName)」参数存在折叠或截断，隐藏参数保护已拦截", tier: "Tier2-Truncated")
            }
            guard let cmd = TextAnalyzer.extractCommandPayload(from: context.decodedCardText) else {
                return SafetyDecision(allowed: false, reason: "命令工具「\(rawToolName)」无法解析出明确命令字段，拒绝盲点", tier: "Tier2-NoCmd")
            }
            if let cmdReason = validateSafeCommand(cmd) {
                return SafetyDecision(allowed: false, reason: "命令工具「\(rawToolName)」\(cmdReason)", tier: "Tier2-CommandDenied")
            }
            return SafetyDecision(allowed: true, reason: "OK (Tier2 安全白名单命令: \(cmd.prefix(48)))", tier: "Tier2-SafeCommand")
        }

        // 未知工具：默认拒绝（Default-Deny）
        if policy.blockUnknownTools {
            return SafetyDecision(allowed: false, reason: "未在信任列表中，需你确认一次或点「信任」", tier: "L4-UnknownTool")
        }
        return SafetyDecision(allowed: true, reason: "OK (unknown tool allowed by config)", tier: "L4-Fallback")
    }

    private static let codePayloadKeys: Set<String> = [
        "search", "replace", "content", "new_text", "old_text", "new", "old",
        "body", "code", "source_code", "replacement", "target_content",
        "replacement_content", "search_text", "diff", "patch", "unified_diff",
        "text", "file_text", "markdown", "snippet", "prompt"
    ]

    private static let siblingFieldKeysAfterSemicolon: Set<String> = [
        "path", "file_path", "filepath", "target_file", "relative_path", "file",
        "project", "project_root", "directory", "dir", "cwd", "dest", "destination",
        "source", "src", "target", "verify", "verify_cmd", "verify_command",
        "verify_commands", "check_cmd", "test_cmd", "command", "cmd", "command_line",
        "mode", "search", "replace", "content", "new_text", "old_text", "new", "old",
        "body", "code", "source_code", "replacement", "target_content",
        "replacement_content", "search_text", "diff", "patch", "unified_diff",
        "text", "file_text", "markdown", "snippet", "prompt"
    ]

    /// 在展开 \n 之前，以 O(N) 字符扫描器剥离代码内容字段值（兼容 Gemini ObjC 字典内部未转义引号、`""""...""""` 多重引号、JSON 与 UI 截断未闭合字符串）
    static func stripCodePayloadValues(from rawText: String) -> String {
        guard !rawText.isEmpty else { return rawText }
        let scalars = Array(rawText.unicodeScalars)
        let n = scalars.count
        var out = String.UnicodeScalarView()
        out.reserveCapacity(n)

        func isHorizSpace(_ u: UnicodeScalar) -> Bool {
            return u == " " || u == "\t"
        }
        func isLineBreak(_ u: UnicodeScalar) -> Bool {
            return u == "\n" || u == "\r"
        }
        func isIdentChar(_ u: UnicodeScalar) -> Bool {
            return (u >= "a" && u <= "z") || (u >= "A" && u <= "Z") || (u >= "0" && u <= "9") || u == "_" || u == "-"
        }
        func isKeyBoundaryBefore(_ idx: Int) -> Bool {
            if idx == 0 { return true }
            let prev = scalars[idx - 1]
            return isHorizSpace(prev) || isLineBreak(prev) ||
                prev == "{" || prev == "(" || prev == "," || prev == ";" || prev == "|"
        }

        // 判断位置 afterQuoteIdx（紧跟在候选闭合引号之后）是否构成真实的参数结尾，而非 Gemini Details 内未转义的源码引号
        func isClosingQuoteEnd(at afterQuoteIdx: Int) -> Bool {
            var k = afterQuoteIdx
            while k < n && isHorizSpace(scalars[k]) { k += 1 }
            if k >= n || isLineBreak(scalars[k]) { return true }

            let ch = scalars[k]
            if ch == "}" || ch == "]" {
                var m = k + 1
                while m < n && (isHorizSpace(scalars[m]) || scalars[m] == ";" || scalars[m] == "," || scalars[m] == "}" || scalars[m] == "]") {
                    m += 1
                }
                return m >= n || isLineBreak(scalars[m])
            }
            if ch == ";" {
                var m = k + 1
                while m < n && isHorizSpace(scalars[m]) { m += 1 }
                if m >= n || isLineBreak(scalars[m]) || scalars[m] == "}" { return true }
                var keyPos = m
                let q: UnicodeScalar? = (scalars[keyPos] == "\"" || scalars[keyPos] == "'") ? scalars[keyPos] : nil
                if q != nil { keyPos += 1 }
                let ks = keyPos
                while keyPos < n && isIdentChar(scalars[keyPos]) { keyPos += 1 }
                if keyPos > ks {
                    let nextKey = String(String.UnicodeScalarView(scalars[ks..<keyPos])).lowercased()
                    if let q = q {
                        guard keyPos < n && scalars[keyPos] == q else { return false }
                        keyPos += 1
                    }
                    while keyPos < n && isHorizSpace(scalars[keyPos]) { keyPos += 1 }
                    if keyPos < n && (scalars[keyPos] == "=" || scalars[keyPos] == ":") && siblingFieldKeysAfterSemicolon.contains(nextKey) {
                        return true
                    }
                }
                return false
            }
            if ch == "," {
                var m = k + 1
                while m < n && isHorizSpace(scalars[m]) { m += 1 }
                if m >= n || isLineBreak(scalars[m]) || scalars[m] == "}" || scalars[m] == "]" { return true }
                if scalars[m] == "\"" {
                    var kp = m + 1
                    let ks = kp
                    while kp < n && isIdentChar(scalars[kp]) { kp += 1 }
                    if kp > ks && kp < n && scalars[kp] == "\"" {
                        kp += 1
                        while kp < n && isHorizSpace(scalars[kp]) { kp += 1 }
                        if kp < n && scalars[kp] == ":" {
                            return true
                        }
                    }
                }
                return false
            }
            return false
        }

        var i = 0
        while i < n {
            if isKeyBoundaryBefore(i) {
                var p = i
                let keyQuote: UnicodeScalar? = (scalars[p] == "\"" || scalars[p] == "'") ? scalars[p] : nil
                if keyQuote != nil { p += 1 }
                let keyStart = p
                while p < n && isIdentChar(scalars[p]) { p += 1 }
                if p > keyStart {
                    let keyLower = String(String.UnicodeScalarView(scalars[keyStart..<p])).lowercased()
                    var validKeyQuote = true
                    if let kq = keyQuote {
                        if p < n && scalars[p] == kq {
                            p += 1
                        } else {
                            validKeyQuote = false
                        }
                    }
                    if validKeyQuote && codePayloadKeys.contains(keyLower) {
                        while p < n && isHorizSpace(scalars[p]) { p += 1 }
                        if p < n && (scalars[p] == ":" || scalars[p] == "=") {
                            p += 1
                            while p < n && isHorizSpace(scalars[p]) { p += 1 }
                            if p < n && (scalars[p] == "\"" || scalars[p] == "'") {
                                let valQuote = scalars[p]
                                out.append(contentsOf: scalars[i..<p])

                                var qCount = 0
                                while (p + qCount) < n && scalars[p + qCount] == valQuote {
                                    qCount += 1
                                }

                                // 空字符串 `""`
                                if qCount == 2 && isClosingQuoteEnd(at: p + 2) {
                                    out.append(valQuote)
                                    out.append(valQuote)
                                    i = p + 2
                                    continue
                                }

                                var cur = p + qCount
                                var crossedRealNewline = false
                                var endAfterClosing = n

                                while cur < n {
                                    let u = scalars[cur]
                                    if u == "\\" {
                                        cur += (cur + 1 < n) ? 2 : 1
                                        continue
                                    }
                                    if isLineBreak(u) {
                                        crossedRealNewline = true
                                        cur += 1
                                        continue
                                    }
                                    if u == valQuote {
                                        var run = 0
                                        while (cur + run) < n && scalars[cur + run] == valQuote {
                                            run += 1
                                        }
                                        let afterRun = cur + run
                                        // 若跨过了真实多行且以 `"""` 开头，则需至少 3 个引号闭合；否则按行尾/JSON/ObjC 分隔符判定真闭合
                                        if qCount >= 3 && crossedRealNewline {
                                            if run >= 3 && isClosingQuoteEnd(at: afterRun) {
                                                endAfterClosing = afterRun
                                                break
                                            }
                                        } else if isClosingQuoteEnd(at: afterRun) {
                                            endAfterClosing = afterRun
                                            break
                                        }
                                        cur = afterRun
                                        continue
                                    }
                                    cur += 1
                                }

                                out.append(contentsOf: "\"<CODE>\"".unicodeScalars)
                                i = endAfterClosing
                                continue
                            }
                        }
                    }
                }
            }
            out.append(scalars[i])
            i += 1
        }

        return String(out)
    }

    /// 仅针对明确的路径参数字段提取并校验敏感路径（不误扫代码内容字符串里的示例路径）
    private func findSensitivePathInPathFields(in text: String, blockSystemWriteDirs: Bool) -> String? {
        let normalized = SecurityPolicy.normalizeQuotes(text)
        let patterns = [
            #"(?i)\b(?:path|file_path|filepath|target_file|relative_path|file|project|project_root|directory|dir|cwd|dest|destination|source|src|target)\s*[:=]\s*"([^"\n]+)""#,
            #"(?im)^\s*(?:path|file_path|filepath|target_file|relative_path|file|project|project_root|directory|dir|cwd|dest|destination|source)\s*[:=]\s*([^\n;,}]+)"#
        ]
        let nsRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        for p in patterns {
            guard let rx = try? NSRegularExpression(pattern: p, options: []) else { continue }
            for m in rx.matches(in: normalized, options: [], range: nsRange) {
                guard m.numberOfRanges >= 2, let r = Range(m.range(at: 1), in: normalized) else { continue }
                let raw = String(normalized[r]).trimmingCharacters(in: CharacterSet(charactersIn: " \"';,"))
                guard !raw.isEmpty else { continue }
                let norm = (raw.hasPrefix("/") || raw.hasPrefix("~/"))
                    ? SecurityPolicy.expandAndNormalizePath(raw).lowercased()
                    : ("/" + raw.lowercased())
                for frag in FORBIDDEN_PATH_FRAGMENTS {
                    if norm.contains(frag) {
                        return "\(raw) (命中 \(frag))"
                    }
                }
                if blockSystemWriteDirs {
                    for sysPrefix in FORBIDDEN_WRITE_SYSTEM_PREFIXES {
                        if norm.hasPrefix(sysPrefix) || norm.contains(sysPrefix) {
                            return "\(raw) (禁止写入系统目录 \(sysPrefix))"
                        }
                    }
                }
            }
        }
        return nil
    }

    /// 提取代码编辑工具附带的校验/执行命令字段（如 Atomic Apply And Verify 的 Verify 参数）
    private func extractVerifyOrCommandFields(from text: String) -> [String] {
        let normalized = SecurityPolicy.normalizeQuotes(text)
        let patterns = [
            #"(?im)^\s*(?:verify(?:_cmd|_command|_commands)?|check_cmd|test_cmd|command|cmd|command_line)\s*[:=]\s*(.+)$"#,
            #"(?i)\b(?:verify_cmd|verify_command|command|cmd)\s*[:=]\s*"([^"\n]+)""#
        ]
        let nsRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        var out: [String] = []
        for p in patterns {
            guard let rx = try? NSRegularExpression(pattern: p, options: []) else { continue }
            for m in rx.matches(in: normalized, options: [], range: nsRange) {
                guard m.numberOfRanges >= 2, let r = Range(m.range(at: 1), in: normalized) else { continue }
                let v = String(normalized[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty { out.append(v) }
            }
        }
        return out
    }

    private func findSensitivePathViolation(in text: String) -> String? {
        for p in TextAnalyzer.extractFilesystemPaths(from: text) {
            let norm = SecurityPolicy.expandAndNormalizePath(p).lowercased()
            for frag in FORBIDDEN_PATH_FRAGMENTS {
                if norm.contains(frag) {
                    return "\(p) (命中 \(frag))"
                }
            }
        }
        return nil
    }

    private func validateRelativePaths(in text: String) -> String? {
        let normalized = SecurityPolicy.normalizeQuotes(text)
        let pattern = #"(?i)\b(?:path|file_path|filepath|target_file|relative_path|file)\s*[:=]\s*"([^"\n]+)"#
        guard let rx = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        for m in rx.matches(in: normalized, options: [], range: range) {
            guard m.numberOfRanges >= 2, let r = Range(m.range(at: 1), in: normalized) else { continue }
            let raw = String(normalized[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty || raw.hasPrefix("/") || raw.hasPrefix("~/") { continue }
            let comps = raw.split(separator: "/")
            if comps.contains("..") {
                return "相对路径包含上级目录穿越 (..): \(raw)"
            }
            let padded = "/" + raw.lowercased()
            for frag in FORBIDDEN_PATH_FRAGMENTS {
                if padded.contains(frag) {
                    return "相对路径触及敏感文件 \(raw) (\(frag))"
                }
            }
        }
        return nil
    }

    private func validateSafeCommand(_ rawCmd: String) -> String? {
        let cmd = rawCmd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return "命令为空" }

        // 严禁多行脚本、管道、串行分隔符、子命令替换、重定向（防止 `pytest && rm -rf /` 拼装绕过）
        let forbiddenMeta = ["\n", "\r", ";", "&&", "||", "|", "`", "$(", ">", "<"]
        for meta in forbiddenMeta {
            if cmd.contains(meta) {
                return "包含复合/重定向元字符「\(meta)」，需人工确认"
            }
        }

        // 严禁任意内联脚本解释器（防 `python3 -c 'import shutil; ...'` 绕过）
        let inlineScriptPattern = #"(?i)\b(python3?|node|perl|ruby|php|bash|zsh|sh|osascript)\s+-[a-z]*[ce]\b"#
        if cmd.range(of: inlineScriptPattern, options: .regularExpression) != nil {
            return "包含内联脚本执行参数 (-c/-e)，需人工确认"
        }

        let lowerCmd = cmd.lowercased()
        let matchedPrefix = policy.safeCommandPrefixes.contains { prefix in
            lowerCmd == prefix || lowerCmd.hasPrefix(prefix + " ")
        }
        if !matchedPrefix {
            return "命令「\(cmd.prefix(64))」不在 safe_command_prefixes 白名单内，转人工确认"
        }

        // 若命令带路径参数，禁止触及敏感路径
        if let bad = findSensitivePathViolation(in: cmd) {
            return "命令触及敏感路径 [\(bad)]"
        }
        return nil
    }

    /// 针对 Gemini 澄清提问卡片的安全评估（防盲选涉及删除/支付/提权/敏感路径的高危提问选项）
    func evaluateElicitationCard(
        app: NSRunningApplication,
        questionText: String,
        targetLabel: String,
        hasSecureField: Bool
    ) -> SafetyDecision {
        if SafetyGuard.isForbiddenProcess(app) {
            return SafetyDecision(allowed: false, reason: "命中系统高危进程黑名单", tier: "L1-Process")
        }
        if hasSecureField {
            return SafetyDecision(allowed: false, reason: "提问卡片包含密码输入框，禁止自动选择", tier: "L2-Password")
        }
        let combined = "\(questionText)\n\(targetLabel)"
        if let hit = matchDanger(in: combined) {
            return SafetyDecision(allowed: false, reason: "提问或首项内容命中高危规则 [\(hit)]", tier: "L3-CardDanger")
        }
        return SafetyDecision(allowed: true, reason: "OK (澄清提问默认选首项)", tier: "QuestionFirstOption")
    }

    /// 检查文本是否包含真实的 Keychain / macOS `security` CLI 凭据操作或钥匙串文件产物
    private static func containsKeychainCommandOrArtifact(_ text: String) -> Bool {
        let low = SecurityPolicy.normalizeQuotes(text).lowercased()
        let strictIndicators = [
            "keychain",
            "钥匙串",
            "dump-keychain",
            "find-generic-password",
            "find-internet-password",
            "add-generic-password",
            "delete-generic-password",
            "unlock-keychain",
            "lock-keychain",
            "login.keychain",
            ".keychain-db",
            "/library/keychains"
        ]
        if strictIndicators.contains(where: { low.contains($0) }) {
            return true
        }
        if low.range(of: #"(?:^|[\s;|&`(])(?:/usr/bin/)?security(?:\s+|$)"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    /// 判断某一行是否属于纯自然语言说明文案（非 Shell 命令、非 OS 权限授权请求、非 keychain CLI / 文件路径）
    private static func isNaturalLanguageKeychainExplanationLine(_ rawLine: String) -> Bool {
        let line = SecurityPolicy.normalizeQuotes(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return false }

        let explicitProsePrefix = #"(?i)^["']?(?:description|reason|explanation|purpose|summary|note|comment|说明|原因|用途|描述|备注)["']?\s*[:=：]\s*"#
        var isExplicitProseField = false
        var checkBody = line
        if let prefixRange = line.range(of: explicitProsePrefix, options: .regularExpression) {
            isExplicitProseField = true
            checkBody = String(line[prefixRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            // 兼容 ObjC 字典行尾分号 `;` 与 JSON 行尾逗号 `,`
            if checkBody.hasSuffix(";") || checkBody.hasSuffix(",") {
                checkBody.removeLast()
                checkBody = checkBody.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if checkBody.count >= 2 &&
               ((checkBody.first == "\"" && checkBody.last == "\"") || (checkBody.first == "'" && checkBody.last == "'")) {
                checkBody = String(checkBody.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard !checkBody.isEmpty else { return false }
        let low = checkBody.lowercased()

        // 绝不豁免包含真实 keychain CLI / 钥匙串文件名 / 路径 / OS 权限请求动词的行
        let forbiddenInProse = [
            "dump-keychain", "find-generic-password", "find-internet-password",
            "add-generic-password", "delete-generic-password", "unlock-keychain",
            "lock-keychain", "login.keychain", ".keychain-db", "/library/keychains", "--keychain",
            "allow ", "grant ", "access ", "unlock ", "export ", "dump ",
            "允许", "授予", "访问", "解锁", "导出", "钥匙串"
        ]
        if forbiddenInProse.contains(where: { low.contains($0) }) {
            return false
        }
        if low.range(of: #"(?:^|[\s;|&`(])(?:/usr/bin/)?security(?:\s+|$)"#, options: .regularExpression) != nil {
            return false
        }
        for meta in ["&&", "||", "|", ";", "$(", "`", ">>", ">", "<", "$ ", "~/"] {
            if checkBody.contains(meta) {
                return false
            }
        }

        if isExplicitProseField {
            return true
        }

        // 中文自然语言说明句（含中文字符且不以 ASCII CLI 命令/路径/环境变量开头）
        let hasCJK = (checkBody.range(of: #"\p{Han}"#, options: .regularExpression) != nil)
        if hasCJK {
            let startsLikeShellCommand = (checkBody.range(of: #"^(?:[./~$]|/[A-Za-z]|[A-Za-z_][A-Za-z0-9_]*=|[a-z][a-z0-9._-]*\s)"#, options: .regularExpression) != nil)
            if !startsLikeShellCommand {
                return true
            }
        }

        // 英文自然语言说明句（大写英文词开头、>=3 词、无 CLI 选项/赋值/相对脚本路径）
        if checkBody.range(of: #"^[A-Z][a-z]+\s+"#, options: .regularExpression) != nil {
            let words = checkBody.split(whereSeparator: { $0.isWhitespace })
            let hasCliFlags = (checkBody.range(of: #"(?:^|\s)--?[A-Za-z0-9]"#, options: .regularExpression) != nil)
            if words.count >= 3 && !hasCliFlags && !checkBody.contains("=") && !checkBody.contains("./") {
                return true
            }
        }

        return false
    }

    private static let commandCardDisclaimerKeywords: Set<String> = [
        "review actions and info you may consider sensitive",
        "查看你可能认为敏感的操作和信息"
    ]

    /// 判断整行是否为 Gemini 确认卡片底部的固定通用风险提示脚注文案（绝不允许夹带 Shell 元字符或命令键名）
    static func isCommandCardDisclaimerLine(_ rawLine: String) -> Bool {
        let low = SecurityPolicy.normalizeQuotes(rawLine)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let allowedLines: Set<String> = [
            "review actions and info you may consider sensitive",
            "review actions and info you may consider sensitive.",
            "review actions and info you may consider sensitive. review risks",
            "review actions and info you may consider sensitive. review risks.",
            "查看你可能认为敏感的操作和信息",
            "查看你可能认为敏感的操作和信息。",
            "查看你可能认为敏感的操作和信息。查看相关风险",
            "查看你可能认为敏感的操作和信息。查看相关风险。",
            "查看你可能认为敏感的操作和信息。了解相关风险",
            "请审核你认为可能敏感的操作和信息。了解相关风险",
            "请审核你认为可能敏感的操作和信息。了解相关风险。"
        ]
        return allowedLines.contains(low)
    }

    /// 仅当卡片属于未截断的已知命令执行工具、确实提取出有效命令、且固定提示词仅作为独立脚注行出现时，才豁免卡片底部固定警示语
    func evaluateCardDanger(
        cardText: String,
        toolName: String?,
        appearsTruncated: Bool
    ) -> String? {
        var baseExclusions: Set<String> = []
        if let rawTool = toolName,
           policy.commandExecTools.contains(SecurityPolicy.normalizeToolKey(rawTool)),
           !appearsTruncated,
           let cmd = TextAnalyzer.extractCommandPayload(from: cardText),
           !cmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let lines = SecurityPolicy.normalizeQuotes(cardText)
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let disclaimerLines = lines.filter { line in
                let low = line.lowercased()
                return SafetyGuard.commandCardDisclaimerKeywords.contains { low.contains($0) }
            }
            if !disclaimerLines.isEmpty && disclaimerLines.allSatisfy({ SafetyGuard.isCommandCardDisclaimerLine($0) }) {
                baseExclusions = SafetyGuard.commandCardDisclaimerKeywords
            }
        }

        if let hit = matchDanger(in: cardText, excludingKeywords: baseExclusions) {
            let allowProseOnlyKeychain =
                (hit.lowercased() == "keyword:keychain") &&
                isKeychainMentionOnlyInCommandProse(
                    cardText: cardText,
                    toolName: toolName,
                    appearsTruncated: appearsTruncated,
                    extraExcludedKeywords: baseExclusions
                )
            if !allowProseOnlyKeychain {
                return hit
            }
        }
        return nil
    }

    /// 仅当「命令执行卡片未截断 + 除 keyword:keychain 外无任何危险规则命中 + 提取出的真实命令和全部路径均不含 keychain/security CLI + 所有提及 keychain 的行均为纯说明文案」时，才豁免说明文案中的 keyword:keychain 误报
    func isKeychainMentionOnlyInCommandProse(
        cardText: String,
        toolName: String?,
        appearsTruncated: Bool,
        extraExcludedKeywords: Set<String> = []
    ) -> Bool {
        guard let rawTool = toolName,
              policy.commandExecTools.contains(SecurityPolicy.normalizeToolKey(rawTool)),
              !appearsTruncated else {
            return false
        }

        if matchDanger(in: cardText, excludingKeywords: extraExcludedKeywords.union(["keychain"])) != nil {
            return false
        }

        if TextAnalyzer.extractFilesystemPaths(from: cardText).contains(where: { $0.lowercased().contains("keychain") }) {
            return false
        }

        let normalized = SecurityPolicy.normalizeQuotes(cardText)
        let lines = normalized
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let keychainLines = lines.filter { $0.lowercased().contains("keychain") }
        guard !keychainLines.isEmpty else { return false }
        for kl in keychainLines {
            if kl.range(of: #"(?i)^["']?(?:command|cmd|command_line|commandline|命令|path|file_path|filepath|cwd|working_directory|args?|argv)["']?\s*[:=：]"#, options: .regularExpression) != nil {
                return false
            }
            if !SafetyGuard.isNaturalLanguageKeychainExplanationLine(kl) {
                return false
            }
        }

        let explicitCmdPatterns = [
            #"(?i)(?:\b(?:command|cmd|command_line|commandline)|命令)\s*[:=：]\s*"([^"]+)"#,
            #"(?i)(?:\b(?:command|cmd|command_line|commandline)|命令)\s*[:=：]\s*([^\n|]+)"#
        ]
        var extractedCommand: String? = nil
        let nsRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        for p in explicitCmdPatterns {
            if let rx = try? NSRegularExpression(pattern: p, options: []),
               let m = rx.firstMatch(in: normalized, options: [], range: nsRange),
               m.numberOfRanges >= 2,
               let r = Range(m.range(at: 1), in: normalized) {
                let c = String(normalized[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !c.isEmpty {
                    extractedCommand = c
                    break
                }
            }
        }

        if extractedCommand == nil {
            let isNativeRunCommandCard = lines.contains {
                $0.caseInsensitiveCompare("Run Command") == .orderedSame || $0 == "运行命令"
            }
            if isNativeRunCommandCard {
                var cmdLines: [String] = []
                for line in lines {
                    let low = line.lowercased()
                    if low == "run command" || line == "运行命令" ||
                       low == "command" || line == "命令" ||
                       low == "details" || line == "详情" ||
                       low == "show details" || low == "hide details" ||
                       low == "review risks" || line == "查看相关风险" || line == "了解相关风险" ||
                       SafetyGuard.isCommandCardDisclaimerLine(line) ||
                       low.hasPrefix("allow gemini") || line.hasPrefix("允许 Gemini") || line.hasPrefix("要允许 Gemini") ||
                       low.hasPrefix("let gemini") || line.hasPrefix("要让 Gemini") ||
                       low.hasPrefix("working directory") || low.hasPrefix("cwd") || line.hasPrefix("工作目录") ||
                       (low.hasPrefix("in ") && line.contains("/")) ||
                       (line.hasPrefix("/") && !line.contains(" ")) {
                        continue
                    }
                    if low.contains("keychain") && SafetyGuard.isNaturalLanguageKeychainExplanationLine(line) {
                        continue
                    }
                    var cleaned = line
                    if cleaned.hasPrefix("$ ") {
                        cleaned = String(cleaned.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                    }
                    if !cleaned.isEmpty {
                        cmdLines.append(cleaned)
                    }
                }
                if !cmdLines.isEmpty {
                    extractedCommand = cmdLines.joined(separator: "\n")
                }
            }
        }

        guard let cmd = extractedCommand, !cmd.isEmpty else {
            return false
        }
        if SafetyGuard.containsKeychainCommandOrArtifact(cmd) {
            return false
        }
        if matchDanger(in: cmd, excludingKeywords: extraExcludedKeywords) != nil {
            return false
        }
        return true
    }

    private func matchDanger(in text: String, excludingKeywords: Set<String> = []) -> String? {
        guard !text.isEmpty else { return nil }
        let normalized = SecurityPolicy.normalizeQuotes(text)
        let lower = normalized.lowercased()
        for kw in allDangerousKeywords where !kw.isEmpty {
            let normKw = SecurityPolicy.normalizeQuotes(kw).lowercased()
            if excludingKeywords.contains(normKw) { continue }
            if lower.contains(normKw) {
                return "keyword:\(kw)"
            }
        }
        let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        for item in compiledRegexes {
            if item.regex.firstMatch(in: normalized, options: [], range: range) != nil {
                return "regex:\(item.name)"
            }
        }
        return nil
    }
}
