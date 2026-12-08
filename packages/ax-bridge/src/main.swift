import Foundation
import AppKit
import ApplicationServices
import CoreAudio

// ============================================================================
// MARK: - 默认配置常量（实际运行优先加载同目录 config.json，支持环境变量与 CLI 参数覆盖）
// ============================================================================

let TARGET_APP_NAME: String = ProcessInfo.processInfo.environment["TARGET_APP_NAME"] ?? "Gemini"

let TARGET_BUTTON_TITLES: [String] = [
    "Allow",
    "Allow once",
    "允许",
    "允许一次",
    "Confirm",
    "确认",
    "Continue",
    "继续",
    "Approve",
    "批准",
    "Proceed"
]

let DEBOUNCE_INTERVAL_MS: Int = 500
let SAME_BUTTON_COOLDOWN_MS: Int = 2500
let EVENT_COALESCE_MS: Int = 200
let DEFAULT_FALLBACK_POLL_MS: Int = 1000
let DEFAULT_HUMAN_DELAY_MIN_MS: Int = 1000
let DEFAULT_HUMAN_DELAY_MAX_MS: Int = 3800
let DEFAULT_ALLOW_EMPTY_CONTEXT: Bool = false
let DEFAULT_ENABLE_ENHANCED_UI: Bool = false
let DEFAULT_AUTO_SWITCH_FLAGGED: Bool = false
let DEFAULT_RETURN_TO_PREVIOUS: Bool = true
let DEFAULT_AUTO_EXPAND_SIDEBAR: Bool = true
let DEFAULT_AUTO_SELECT_FIRST_QUESTION_OPTION: Bool = true
let DEFAULT_IDLE_BEFORE_SWITCH_MS: Int = 5000
let DEFAULT_SIDEBAR_SWITCH_COOLDOWN_MS: Int = 5000
let DEFAULT_STALE_ALERT_MINUTES: Int = 10
let APP_BUNDLE_ID: String = "com.gemini-forge.ax-bridge"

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
    "format disk", "factory reset", "irreversible", "cannot be undone", "can't be undone",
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
    ("modify system directory", #"(?i)(?:>>?\s*|\b(?:rm|mv|cp|tee|chmod|chown|install|ln)\b[^;\n|&]*\s+)(?:/etc/|/system/|/library/)"#)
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
// MARK: - 路径管理与分级安全策略配置 (config.json)
// ============================================================================

struct AppPaths {
    let projectDir: URL
    let configURL: URL
    let logsDir: URL
    let logFileURL: URL
    let inspectOutputURL: URL

    static let shared: AppPaths = {
        let fm = FileManager.default
        let bundleURL = Bundle.main.bundleURL
        let candidateDir: URL
        if bundleURL.pathExtension == "app" {
            candidateDir = bundleURL.deletingLastPathComponent()
        } else {
            let execURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            candidateDir = execURL.deletingLastPathComponent()
        }

        let useCandidate = fm.isWritableFile(atPath: candidateDir.path)
        let baseDir: URL
        let logsDir: URL
        if useCandidate {
            baseDir = candidateDir
            logsDir = candidateDir.appendingPathComponent("logs", isDirectory: true)
        } else {
            let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appendingPathComponent("GeminiAXBridge", isDirectory: true)
            let userLogs = fm.urls(for: .libraryDirectory, in: .userDomainMask).first!
                .appendingPathComponent("Logs/GeminiAXBridge", isDirectory: true)
            baseDir = appSupport
            logsDir = userLogs
        }

        try? fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: logsDir, withIntermediateDirectories: true)

        return AppPaths(
            projectDir: baseDir,
            configURL: baseDir.appendingPathComponent("config.json"),
            logsDir: logsDir,
            logFileURL: logsDir.appendingPathComponent("ax-bridge.log"),
            inspectOutputURL: logsDir.appendingPathComponent("inspect_dump.txt")
        )
    }()
}

struct SecurityPolicyConfig: Codable {
    /// "blacklist_only"（默认全自动：拦截危险操作，其余放行）或 "allowlist_tiered"（严格安全：仅放行已信任工具）
    var mode: String?
    /// 严格模式下自动放行的只读与协作工具
    var auto_allow_tools: [String]?
    /// 严格模式下安全的非工具类系统确认提示卡关键词（如大仓库跳过备份继续）
    var auto_allow_prompt_cards: [String]?
    /// 严格模式下允许的代码修改工具（目录边界由 Gemini 自身 Connected Folders + 沙箱负责）
    var workspace_write_tools: [String]?
    /// 命令执行类工具（折叠隐藏命令与 -c/-e 内联脚本保护；严格模式下额外校对安全命令前缀）
    var command_exec_tools: [String]?
    /// 高危/个人隐私工具黑名单（所有模式一律拦截）
    var always_block_tools: [String]?
    /// 严格模式下允许自动放行的安全命令前缀
    var safe_command_prefixes: [String]?
    /// 对高危命令/严格模式写入，若 Details 被 UI 折叠或截断，是否拦截
    var block_truncated_for_risky_tools: Bool?
    /// 严格模式下未登记工具是否转人工确认
    var block_unknown_tools: Bool?
    /// 每分钟最大自动点击次数（防 Agent 死循环熔断）
    var max_clicks_per_minute: Int?
    /// 拦截时是否播放温和提示音并在菜单栏显示角标
    var notify_on_block: Bool?

    static func defaultPolicy() -> SecurityPolicyConfig {
        return SecurityPolicyConfig(
            mode: "blacklist_only",
            auto_allow_tools: [
                "Swarm Join", "Swarm Status", "Swarm Dashboard", "Swarm Sync", "Swarm Poll",
                "Swarm Leave", "Swarm Members", "Swarm Messages", "Swarm Inbox", "Swarm Finish",
                "Swarm Team", "Swarm Report", "Message Send", "File Lock",
                "Task Create", "Task List", "Task Update", "Task Claim", "Task Get", "Task Complete",
                "Note Set", "Note Get", "Note List",
                "Read File", "Read Multiple Files", "View File", "List Dir", "List Directory",
                "Find Files", "Find By Name", "Find Folders", "Search", "Search Code", "Search Files",
                "Grep", "Grep Search", "File Info", "Get File Info", "Command Status",
                "Git Status", "Git Diff", "Git Log", "Git Show", "Git Branch"
            ],
            auto_allow_prompt_cards: [
                "Backup can't be completed",
                "backup limit",
                "continue without a backup",
                "Manage alerts for failed backups",
                "Backup failed for ",
                "too large to back up",
                "more than 100,000 files",
                "backup failed and was ignored",
                "无法完成备份",
                "备份无法完成",
                "未能完成备份",
                "继续而不备份",
                "不使用备份继续",
                "不备份并继续",
                "的备份失败",
                "过大，无法备份",
                "文件备份上限",
                "备份文件数上限",
                "超过备份限制",
                "超出备份限制",
                "备份失败提醒",
                "管理失败备份"
            ],
            workspace_write_tools: [
                "Write File", "Write To File", "Edit File", "Create File", "Create Directory", "Edit Block",
                "Replace File Content", "Multi Replace File Content", "Multi Edit",
                "Apply Patch", "Patch File", "Save File", "Update File", "Modify File",
                "Move File"
            ],
            command_exec_tools: [
                "Run Command", "Execute Command", "Start Process", "Interact With Process",
                "Bash", "Shell", "Terminal", "Run Shell Command"
            ],
            always_block_tools: [
                "Gmail", "Send Email", "Draft Email", "Delete Email",
                "Mail", "Apple Mail", "Control Mail",
                "Calendar", "Create Event", "Delete Event", "Update Event",
                "Messages", "Apple Messages", "Control Messages", "Send Message",
                "Contacts", "Notes", "Apple Notes", "Control Notes", "Reminders",
                "Delete File", "Remove File", "Force Kill",
                "Run Applescript", "Run Script", "Run Python",
                "Paste To Cursor", "Generate And Paste", "Upload To Drive",
                "Computer Control",
                "Browser Click", "Browser Fill", "Browser Fill Form",
                "Browser Handle Dialog", "Browser Evaluate Script",
                "Swarm Reset"
            ],
            safe_command_prefixes: [
                "ls", "pwd", "cat", "head", "tail", "wc", "stat", "file", "which", "echo",
                "rg", "grep", "fd", "tree",
                "git status", "git diff", "git log", "git show", "git branch --list", "git branch -a", "git rev-parse",
                "pytest", "python3 -m pytest", "python -m pytest", "python3 -m unittest", "python3 -m py_compile",
                "vitest", "pnpm test", "pnpm run test", "pnpm run typecheck", "pnpm run lint",
                "npm test", "npx tsc --noEmit", "tsc --noEmit",
                "cargo test", "cargo check", "go test", "swift test", "swiftc -typecheck",
                "ruff check", "flake8", "mypy", "eslint", "prettier --check"
            ],
            block_truncated_for_risky_tools: true,
            block_unknown_tools: true,
            max_clicks_per_minute: 12,
            notify_on_block: true
        )
    }
}

struct SecurityPolicy {
    var mode: String
    var autoAllowTools: Set<String>
    var autoAllowPromptCards: [String]
    var workspaceWriteTools: Set<String>
    var commandExecTools: Set<String>
    var alwaysBlockTools: Set<String>
    var safeCommandPrefixes: [String]
    var blockTruncatedForRiskyTools: Bool
    var blockUnknownTools: Bool
    var maxClicksPerMinute: Int
    var notifyOnBlock: Bool

    static func normalizeQuotes(_ text: String) -> String {
        return text
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "“", with: "\"")
            .replacingOccurrences(of: "”", with: "\"")
    }

    static func normalizeToolKey(_ name: String) -> String {
        return normalizeQuotes(name)
            .lowercased()
            .replacingOccurrences(of: #"[\s_\-]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func from(_ cfg: SecurityPolicyConfig?) -> SecurityPolicy {
        let def = SecurityPolicyConfig.defaultPolicy()
        return SecurityPolicy(
            mode: cfg?.mode ?? def.mode ?? "blacklist_only",
            autoAllowTools: Set((cfg?.auto_allow_tools ?? def.auto_allow_tools ?? []).map(normalizeToolKey)),
            autoAllowPromptCards: (cfg?.auto_allow_prompt_cards ?? def.auto_allow_prompt_cards ?? []).map {
                normalizeQuotes($0).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty },
            workspaceWriteTools: Set((cfg?.workspace_write_tools ?? def.workspace_write_tools ?? []).map(normalizeToolKey)),
            commandExecTools: Set((cfg?.command_exec_tools ?? def.command_exec_tools ?? []).map(normalizeToolKey)),
            alwaysBlockTools: Set((cfg?.always_block_tools ?? def.always_block_tools ?? []).map(normalizeToolKey)),
            safeCommandPrefixes: (cfg?.safe_command_prefixes ?? def.safe_command_prefixes ?? []).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }.filter { !$0.isEmpty },
            blockTruncatedForRiskyTools: cfg?.block_truncated_for_risky_tools ?? def.block_truncated_for_risky_tools ?? true,
            blockUnknownTools: cfg?.block_unknown_tools ?? def.block_unknown_tools ?? true,
            maxClicksPerMinute: max(1, cfg?.max_clicks_per_minute ?? def.max_clicks_per_minute ?? 12),
            notifyOnBlock: cfg?.notify_on_block ?? def.notify_on_block ?? true
        )
    }

    static func expandAndNormalizePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }
}

struct FileConfig: Codable {
    var target_app_name: String?
    var target_button_titles: [String]?
    var debounce_ms: Int?
    var same_button_cooldown_ms: Int?
    var event_coalesce_ms: Int?
    var fallback_poll_ms: Int?
    var human_delay_min_ms: Int?
    var human_delay_max_ms: Int?
    var dry_run: Bool?
    var allow_empty_context: Bool?
    var enable_enhanced_ui: Bool?
    var required_context_keywords: [String]?
    var extra_dangerous_keywords: [String]?
    var max_depth: Int?
    var max_nodes: Int?
    var inspect_wait_ms: Int?
    var verbose: Bool?
    var auto_switch_flagged_conversations: Bool?
    var return_to_previous_conversation: Bool?
    var auto_expand_collapsed_sidebar: Bool?
    var auto_select_first_question_option: Bool?
    var idle_before_switch_ms: Int?
    var sidebar_switch_cooldown_ms: Int?
    var excluded_conversations: [String]?
    var excluded_conversation_keywords: [String]?
    var stale_alert_minutes: Int?
    var security_policy: SecurityPolicyConfig?
    var swarm_auto_resume: SwarmAutoResumeConfig?

    static func defaultTemplate() -> FileConfig {
        return FileConfig(
            target_app_name: "Gemini",
            target_button_titles: TARGET_BUTTON_TITLES,
            debounce_ms: DEBOUNCE_INTERVAL_MS,
            same_button_cooldown_ms: SAME_BUTTON_COOLDOWN_MS,
            event_coalesce_ms: EVENT_COALESCE_MS,
            fallback_poll_ms: DEFAULT_FALLBACK_POLL_MS,
            human_delay_min_ms: DEFAULT_HUMAN_DELAY_MIN_MS,
            human_delay_max_ms: DEFAULT_HUMAN_DELAY_MAX_MS,
            dry_run: false,
            allow_empty_context: DEFAULT_ALLOW_EMPTY_CONTEXT,
            enable_enhanced_ui: DEFAULT_ENABLE_ENHANCED_UI,
            required_context_keywords: [],
            extra_dangerous_keywords: [],
            max_depth: 48,
            max_nodes: 8000,
            inspect_wait_ms: 400,
            verbose: false,
            auto_switch_flagged_conversations: DEFAULT_AUTO_SWITCH_FLAGGED,
            return_to_previous_conversation: DEFAULT_RETURN_TO_PREVIOUS,
            auto_expand_collapsed_sidebar: DEFAULT_AUTO_EXPAND_SIDEBAR,
            auto_select_first_question_option: DEFAULT_AUTO_SELECT_FIRST_QUESTION_OPTION,
            idle_before_switch_ms: DEFAULT_IDLE_BEFORE_SWITCH_MS,
            sidebar_switch_cooldown_ms: DEFAULT_SIDEBAR_SWITCH_COOLDOWN_MS,
            excluded_conversations: [],
            excluded_conversation_keywords: [],
            stale_alert_minutes: DEFAULT_STALE_ALERT_MINUTES,
            security_policy: SecurityPolicyConfig.defaultPolicy(),
            swarm_auto_resume: SwarmAutoResumeConfig.defaultConfig()
        )
    }
}

struct Config {
    var appName: String = TARGET_APP_NAME
    var buttonTitles: [String] = TARGET_BUTTON_TITLES
    var debounceMs: Int = DEBOUNCE_INTERVAL_MS
    var sameButtonCooldownMs: Int = SAME_BUTTON_COOLDOWN_MS
    var eventCoalesceMs: Int = EVENT_COALESCE_MS
    var fallbackPollMs: Int = DEFAULT_FALLBACK_POLL_MS
    var humanDelayMinMs: Int = DEFAULT_HUMAN_DELAY_MIN_MS
    var humanDelayMaxMs: Int = DEFAULT_HUMAN_DELAY_MAX_MS
    var inspectMode: Bool = false
    var listAppsMode: Bool = false
    var cliMode: Bool = false
    var dryRun: Bool = false
    var buttonsOnly: Bool = false
    var maxDepth: Int = 48
    var maxNodes: Int = 8000
    var inspectWaitMs: Int = 400
    var allowEmptyContext: Bool = DEFAULT_ALLOW_EMPTY_CONTEXT
    var enableEnhancedUI: Bool = DEFAULT_ENABLE_ENHANCED_UI
    var autoSwitchFlaggedConversations: Bool = DEFAULT_AUTO_SWITCH_FLAGGED
    var returnToPreviousConversation: Bool = DEFAULT_RETURN_TO_PREVIOUS
    var autoExpandCollapsedSidebar: Bool = DEFAULT_AUTO_EXPAND_SIDEBAR
    var autoSelectFirstQuestionOption: Bool = DEFAULT_AUTO_SELECT_FIRST_QUESTION_OPTION
    var idleBeforeSwitchMs: Int = DEFAULT_IDLE_BEFORE_SWITCH_MS
    var sidebarSwitchCooldownMs: Int = DEFAULT_SIDEBAR_SWITCH_COOLDOWN_MS
    var excludedConversations: [String] = []
    var excludedConversationKeywords: [String] = []
    var staleAlertMinutes: Int = DEFAULT_STALE_ALERT_MINUTES
    var requiredContextKeywords: [String] = []
    var extraDangerousKeywords: [String] = []
    var verbose: Bool = false
    var configPathOverride: String? = nil
    var policyConfig: SecurityPolicyConfig = SecurityPolicyConfig.defaultPolicy()
    var swarmAutoResume: SwarmAutoResumeConfig = SwarmAutoResumeConfig.defaultConfig()

    var policy: SecurityPolicy { SecurityPolicy.from(policyConfig) }

    var effectiveConfigURL: URL {
        if let path = configPathOverride, !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return AppPaths.shared.configURL
    }

    mutating func apply(_ fc: FileConfig) {
        if let v = fc.target_app_name { self.appName = v }
        if let v = fc.target_button_titles, !v.isEmpty { self.buttonTitles = v }
        if let v = fc.debounce_ms { self.debounceMs = max(0, v) }
        if let v = fc.same_button_cooldown_ms { self.sameButtonCooldownMs = max(0, v) }
        if let v = fc.event_coalesce_ms { self.eventCoalesceMs = max(0, v) }
        if let v = fc.fallback_poll_ms { self.fallbackPollMs = max(0, v) }
        if let v = fc.human_delay_min_ms { self.humanDelayMinMs = max(0, v) }
        if let v = fc.human_delay_max_ms { self.humanDelayMaxMs = max(self.humanDelayMinMs, v) }
        if self.humanDelayMaxMs < self.humanDelayMinMs { self.humanDelayMaxMs = self.humanDelayMinMs }
        if let v = fc.dry_run { self.dryRun = v }
        if let v = fc.allow_empty_context { self.allowEmptyContext = v }
        if let v = fc.enable_enhanced_ui { self.enableEnhancedUI = v }
        if let v = fc.auto_switch_flagged_conversations { self.autoSwitchFlaggedConversations = v }
        if let v = fc.return_to_previous_conversation { self.returnToPreviousConversation = v }
        if let v = fc.auto_expand_collapsed_sidebar { self.autoExpandCollapsedSidebar = v }
        if let v = fc.auto_select_first_question_option { self.autoSelectFirstQuestionOption = v }
        if let v = fc.idle_before_switch_ms { self.idleBeforeSwitchMs = max(0, v) }
        if let v = fc.sidebar_switch_cooldown_ms { self.sidebarSwitchCooldownMs = max(500, v) }
        if let v = fc.excluded_conversations { self.excludedConversations = v }
        if let v = fc.excluded_conversation_keywords { self.excludedConversationKeywords = v }
        if let v = fc.stale_alert_minutes { self.staleAlertMinutes = max(0, v) }
        if let v = fc.required_context_keywords { self.requiredContextKeywords = v }
        if let v = fc.extra_dangerous_keywords { self.extraDangerousKeywords = v }
        if let v = fc.max_depth { self.maxDepth = max(1, v) }
        if let v = fc.max_nodes { self.maxNodes = max(100, v) }
        if let v = fc.inspect_wait_ms { self.inspectWaitMs = max(0, v) }
        if let v = fc.verbose { self.verbose = v }
        if let sp = fc.security_policy { self.policyConfig = sp }
        if let sr = fc.swarm_auto_resume { self.swarmAutoResume = sr }
    }

    func toFileConfig() -> FileConfig {
        return FileConfig(
            target_app_name: appName,
            target_button_titles: buttonTitles,
            debounce_ms: debounceMs,
            same_button_cooldown_ms: sameButtonCooldownMs,
            event_coalesce_ms: eventCoalesceMs,
            fallback_poll_ms: fallbackPollMs,
            human_delay_min_ms: humanDelayMinMs,
            human_delay_max_ms: humanDelayMaxMs,
            dry_run: dryRun,
            allow_empty_context: allowEmptyContext,
            enable_enhanced_ui: enableEnhancedUI,
            required_context_keywords: requiredContextKeywords,
            extra_dangerous_keywords: extraDangerousKeywords,
            max_depth: maxDepth,
            max_nodes: maxNodes,
            inspect_wait_ms: inspectWaitMs,
            verbose: verbose,
            auto_switch_flagged_conversations: autoSwitchFlaggedConversations,
            return_to_previous_conversation: returnToPreviousConversation,
            auto_expand_collapsed_sidebar: autoExpandCollapsedSidebar,
            auto_select_first_question_option: autoSelectFirstQuestionOption,
            idle_before_switch_ms: idleBeforeSwitchMs,
            sidebar_switch_cooldown_ms: sidebarSwitchCooldownMs,
            excluded_conversations: excludedConversations,
            excluded_conversation_keywords: excludedConversationKeywords,
            stale_alert_minutes: staleAlertMinutes,
            security_policy: policyConfig,
            swarm_auto_resume: swarmAutoResume
        )
    }

    func isConversationExcluded(id: String?, title: String) -> Bool {
        if let id = id, !id.isEmpty, excludedConversations.contains(id) {
            return true
        }
        let lowTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowTitle.isEmpty else { return false }
        for ex in excludedConversations where !ex.isEmpty {
            if lowTitle == ex.lowercased() { return true }
        }
        for kw in excludedConversationKeywords where !kw.isEmpty {
            if lowTitle.contains(kw.lowercased()) { return true }
        }
        return false
    }
}

/// 登录时自动启动管理（使用用户级 LaunchAgent，本地 ad-hoc 签名 .app 100% 稳定生效）
enum LoginItemManager {
    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(APP_BUNDLE_ID).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        let fm = FileManager.default
        if !enabled {
            try? fm.removeItem(at: plistURL)
            Logger.log("CONFIG", "已关闭登录时自动启动（已移除 \(plistURL.path)）")
            return true
        }
        let execPath = Bundle.main.executablePath ?? URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
        let logsDir = AppPaths.shared.logsDir.path
        let plist: [String: Any] = [
            "Label": APP_BUNDLE_ID,
            "ProgramArguments": [execPath],
            "RunAtLoad": true,
            "KeepAlive": false,
            "ProcessType": "Interactive",
            "StandardOutPath": "\(logsDir)/launchd_stdout.log",
            "StandardErrorPath": "\(logsDir)/launchd_stderr.log"
        ]
        do {
            try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
            Logger.log("CONFIG", "已开启登录时自动启动 -> \(plistURL.path)")
            return true
        } catch {
            Logger.log("ERROR", "写入 LaunchAgent 失败: \(error.localizedDescription)")
            return false
        }
    }
}

enum ConfigStore {
    static func load(from url: URL) -> FileConfig? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(FileConfig.self, from: data)
        } catch {
            Logger.log("WARN", "解析配置文件失败 (\(url.path)): \(error.localizedDescription)")
            return nil
        }
    }

    static func ensureDefaultFile(at url: URL) {
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        save(FileConfig.defaultTemplate(), to: url)
    }

    static func save(_ fc: FileConfig, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(fc)
            try data.write(to: url, options: .atomic)
        } catch {
            Logger.log("ERROR", "写入配置文件失败 (\(url.path)): \(error.localizedDescription)")
        }
    }
}

func printUsage() {
    let usage = """
    用法:
      gemini-ax-bridge [选项]
      （直接双击 GeminiAXBridge.app 将以菜单栏后台常驻模式启动）

    运行模式:
      (双击 .app)                菜单栏后台常驻模式（支持工具白名单分级、拦截提醒、一键 Inspect）
      --cli                      纯命令行前台监听模式（日志输出至终端，Ctrl+C 退出）
      --inspect                  自动开启 AXManualAccessibility 后快速 dump UI 树、按钮与安全预检
      --list-apps                列出当前运行的所有桌面 App 名称与 Bundle ID
      --dry-run                  演练模式：执行监听、结构化安全审查并输出日志，但不执行 AXPress

    常用选项:
      --config <路径>            指定自定义 config.json 路径（默认: \(AppPaths.shared.configURL.path)）
      --app <名称>               覆盖 target_app_name（支持 App 名 / Bundle ID / 可执行文件名）
      --titles <a,b,c>           覆盖 target_button_titles（逗号分隔，默认: Allow,允许,确认）
      --debounce-ms <毫秒>       全局点击防抖间隔（默认: \(DEBOUNCE_INTERVAL_MS)）
      --cooldown-ms <毫秒>       同一按钮防重入冷却时间（默认: \(SAME_BUTTON_COOLDOWN_MS)）
      --fallback-poll-ms <毫秒>  低频保底轮询毫秒数（默认: \(DEFAULT_FALLBACK_POLL_MS)，0 表示纯事件驱动）
      --policy-mode <模式>       安全策略模式: allowlist_tiered（默认严格分级）| blacklist_only
      --require-context <a,b>    上下文白名单关键词（逗号分隔）
      --allow-empty-context      允许父容器非按钮文本为空时点击（默认关闭）
      --enhanced-ui              额外设置 AXEnhancedUserInterface=true
      --verbose                  输出精简扫描调试日志

    --inspect 专用选项:
      --buttons-only             只输出按钮汇总列表，不打印完整层级树
      --max-depth <数字>         遍历最大深度（默认: 48）
      --max-nodes <数字>         单次最大遍历节点数（默认: 8000）
      --wait-ms <毫秒>           设置 AXManualAccessibility 后等待树异步构建的毫秒数（默认: 400）
      -h, --help                 显示帮助信息
    """
    print(usage)
}

func loadMergedConfig() -> Config {
    let args = Array(CommandLine.arguments.dropFirst())
    var configPathOverride: String? = nil

    var idx = 0
    while idx < args.count {
        let arg = args[idx]
        if arg == "-h" || arg == "--help" {
            printUsage()
            exit(0)
        }
        if arg == "--config", idx + 1 < args.count {
            configPathOverride = args[idx + 1]
            idx += 1
        }
        idx += 1
    }

    var config = Config()
    config.configPathOverride = configPathOverride
    let cfgURL = config.effectiveConfigURL
    ConfigStore.ensureDefaultFile(at: cfgURL)

    if let fc = ConfigStore.load(from: cfgURL) {
        config.apply(fc)
    }

    if let envApp = ProcessInfo.processInfo.environment["TARGET_APP_NAME"], !envApp.isEmpty {
        config.appName = envApp
    }

    var i = 0
    while i < args.count {
        let arg = args[i]
        func nextValue() -> String {
            guard i + 1 < args.count else {
                fputs("错误: 参数 \(arg) 缺少值\n", stderr)
                exit(2)
            }
            i += 1
            return args[i]
        }

        if arg.hasPrefix("-psn_") {
            i += 1
            continue
        }

        switch arg {
        case "--config":
            _ = nextValue()
        case "--cli":
            config.cliMode = true
        case "--inspect":
            config.inspectMode = true
        case "--list-apps":
            config.listAppsMode = true
        case "--dry-run":
            config.dryRun = true
        case "--buttons-only":
            config.buttonsOnly = true
        case "--allow-empty-context":
            config.allowEmptyContext = true
        case "--enhanced-ui":
            config.enableEnhancedUI = true
        case "--verbose":
            config.verbose = true
        case "--app":
            config.appName = nextValue()
        case "--policy-mode":
            config.policyConfig.mode = nextValue()
        case "--titles":
            config.buttonTitles = nextValue()
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        case "--require-context":
            config.requiredContextKeywords = nextValue()
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        case "--debounce-ms":
            config.debounceMs = max(0, Int(nextValue()) ?? DEBOUNCE_INTERVAL_MS)
        case "--cooldown-ms":
            config.sameButtonCooldownMs = max(0, Int(nextValue()) ?? SAME_BUTTON_COOLDOWN_MS)
        case "--fallback-poll-ms":
            config.fallbackPollMs = max(0, Int(nextValue()) ?? DEFAULT_FALLBACK_POLL_MS)
        case "--max-depth":
            config.maxDepth = max(1, Int(nextValue()) ?? 48)
        case "--max-nodes":
            config.maxNodes = max(100, Int(nextValue()) ?? 8000)
        case "--wait-ms":
            config.inspectWaitMs = max(0, Int(nextValue()) ?? 400)
        default:
            fputs("警告: 忽略未知参数 \(arg)\n", stderr)
        }
        i += 1
    }
    return config
}

// ============================================================================
// MARK: - 实时日志（终端 + 持久化日志文件自动轮转）
// ============================================================================

enum Logger {
    private static let lock = NSLock()
    private static let maxLogBytes: UInt64 = 5 * 1024 * 1024
    private static let formatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()

    static func log(_ level: String, _ message: String) {
        let ts = formatter.string(from: Date())
        let line = "[\(ts)] [\(level)] \(message)"
        print(line)
        appendToFile(line + "\n")
    }

    private static func appendToFile(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        let url = AppPaths.shared.logFileURL
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? UInt64,
           size > maxLogBytes {
            let backup = url.deletingPathExtension().appendingPathExtension("prev.log")
            try? fm.removeItem(at: backup)
            try? fm.moveItem(at: url, to: backup)
        }
        guard let data = text.data(using: .utf8) else { return }
        if fm.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}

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
                   low == "details" || line == "详情" ||
                   low == "show details" || low == "hide details" ||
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
// MARK: - AXUIElement 批量读取与辅助封装（单次批量 IPC + SwiftUI/Electron 兼容）
// ============================================================================

struct AXElementBox: Hashable {
    let element: AXUIElement

    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(element))
    }

    static func == (lhs: AXElementBox, rhs: AXElementBox) -> Bool {
        return CFEqual(lhs.element, rhs.element)
    }
}

struct NodeSnapshot {
    let role: String
    let subrole: String
    let title: String
    let desc: String
    let identifier: String
    let value: String
    let enabled: Bool
    let visibleChildren: [AXUIElement]
    let children: [AXUIElement]
    let sheets: [AXUIElement]
}

struct ParentContext {
    let windowTitle: String
    let toolName: String?
    let nonButtonText: String
    let rawCardText: String
    let decodedCardText: String
    let displayTextForLog: String
    let hasSecureField: Bool
    let hasEditableTextField: Bool
    let appearsTruncated: Bool
    let hasCollapsedDisclosure: Bool
    let insideToolbar: Bool
    let insideDialogOrSheet: Bool
    let insideTurnNavigation: Bool
    let hasSiblingCancelOrSecondaryButton: Bool

    init(
        windowTitle: String,
        toolName: String?,
        nonButtonText: String,
        rawCardText: String,
        decodedCardText: String,
        displayTextForLog: String,
        hasSecureField: Bool,
        hasEditableTextField: Bool = false,
        appearsTruncated: Bool,
        hasCollapsedDisclosure: Bool,
        insideToolbar: Bool = false,
        insideDialogOrSheet: Bool = false,
        insideTurnNavigation: Bool = false,
        hasSiblingCancelOrSecondaryButton: Bool = false
    ) {
        self.windowTitle = windowTitle
        self.toolName = toolName
        self.nonButtonText = nonButtonText
        self.rawCardText = rawCardText
        self.decodedCardText = decodedCardText
        self.displayTextForLog = displayTextForLog
        self.hasSecureField = hasSecureField
        self.hasEditableTextField = hasEditableTextField
        self.appearsTruncated = appearsTruncated
        self.hasCollapsedDisclosure = hasCollapsedDisclosure
        self.insideToolbar = insideToolbar
        self.insideDialogOrSheet = insideDialogOrSheet
        self.insideTurnNavigation = insideTurnNavigation
        self.hasSiblingCancelOrSecondaryButton = hasSiblingCancelOrSecondaryButton
    }
}

enum AXHelper {
    private static let fastWatchAttrs: CFArray = [
        kAXRoleAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXIdentifierAttribute,
        kAXValueAttribute,
        kAXEnabledAttribute,
        kAXVisibleChildrenAttribute,
        kAXChildrenAttribute,
        "AXSheets"
    ] as CFArray

    /// 侧边栏专用轻量属性组（跳过 AXValue/AXVisibleChildren/AXSheets，降低高负载下 135+ 侧边栏节点的 IPC 开销）
    private static let fastSidebarAttrs: CFArray = [
        kAXRoleAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXIdentifierAttribute,
        kAXEnabledAttribute,
        kAXChildrenAttribute
    ] as CFArray

    private static let fullInspectAttrs: CFArray = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXIdentifierAttribute,
        kAXValueAttribute,
        kAXEnabledAttribute,
        kAXVisibleChildrenAttribute,
        kAXChildrenAttribute,
        "AXSheets"
    ] as CFArray

    private static let contextScanAttrs: CFArray = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXValueAttribute,
        kAXExpandedAttribute,
        kAXChildrenAttribute
    ] as CFArray

    static func checkAccessibilityPermission(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    @discardableResult
    static func enableManualAccessibility(pid: pid_t, enableEnhancedUI: Bool) -> (manual: AXError, enhanced: AXError?) {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.6)
        let manualErr = AXUIElementSetAttributeValue(
            appElement,
            "AXManualAccessibility" as CFString,
            kCFBooleanTrue
        )
        var enhancedErr: AXError? = nil
        if enableEnhancedUI {
            enhancedErr = AXUIElementSetAttributeValue(
                appElement,
                "AXEnhancedUserInterface" as CFString,
                kCFBooleanTrue
            )
        }
        return (manualErr, enhancedErr)
    }

    private static func extractString(_ raw: AnyObject?) -> String {
        guard let raw = raw else { return "" }
        if let s = raw as? String { return s }
        if let a = raw as? NSAttributedString { return a.string }
        return ""
    }

    private static func extractBool(_ raw: AnyObject?, defaultVal: Bool) -> Bool {
        guard let raw = raw else { return defaultVal }
        if let n = raw as? NSNumber { return n.boolValue }
        return defaultVal
    }

    private static func extractElements(_ raw: AnyObject?) -> [AXUIElement] {
        guard let arr = raw as? [AnyObject], !arr.isEmpty else { return [] }
        var out: [AXUIElement] = []
        out.reserveCapacity(arr.count)
        for item in arr where CFGetTypeID(item) == AXUIElementGetTypeID() {
            out.append(item as! AXUIElement)
        }
        return out
    }

    static func fastWatchSnapshot(_ element: AXUIElement) -> NodeSnapshot {
        var values: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element,
            fastWatchAttrs,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &values
        )
        guard err == .success, let arr = values as? [AnyObject], arr.count == 9 else {
            return NodeSnapshot(
                role: role(element),
                subrole: "",
                title: title(element),
                desc: desc(element),
                identifier: identifier(element),
                value: valueText(element),
                enabled: isEnabled(element),
                visibleChildren: [],
                children: elementsAttr(element, kAXChildrenAttribute),
                sheets: []
            )
        }
        return NodeSnapshot(
            role: extractString(arr[0]),
            subrole: "",
            title: extractString(arr[1]),
            desc: extractString(arr[2]),
            identifier: extractString(arr[3]),
            value: extractString(arr[4]),
            enabled: extractBool(arr[5], defaultVal: true),
            visibleChildren: extractElements(arr[6]),
            children: extractElements(arr[7]),
            sheets: extractElements(arr[8])
        )
    }

    static func fastSidebarSnapshot(_ element: AXUIElement) -> NodeSnapshot {
        var values: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element,
            fastSidebarAttrs,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &values
        )
        guard err == .success, let arr = values as? [AnyObject], arr.count == 6 else {
            return NodeSnapshot(
                role: role(element),
                subrole: "",
                title: title(element),
                desc: desc(element),
                identifier: identifier(element),
                value: "",
                enabled: isEnabled(element),
                visibleChildren: [],
                children: elementsAttr(element, kAXChildrenAttribute),
                sheets: []
            )
        }
        return NodeSnapshot(
            role: extractString(arr[0]),
            subrole: "",
            title: extractString(arr[1]),
            desc: extractString(arr[2]),
            identifier: extractString(arr[3]),
            value: "",
            enabled: extractBool(arr[4], defaultVal: true),
            visibleChildren: [],
            children: extractElements(arr[5]),
            sheets: []
        )
    }

    static func fullInspectSnapshot(_ element: AXUIElement) -> NodeSnapshot {
        var values: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element,
            fullInspectAttrs,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &values
        )
        guard err == .success, let arr = values as? [AnyObject], arr.count == 10 else {
            return NodeSnapshot(
                role: role(element),
                subrole: subrole(element),
                title: title(element),
                desc: desc(element),
                identifier: identifier(element),
                value: valueText(element),
                enabled: isEnabled(element),
                visibleChildren: [],
                children: elementsAttr(element, kAXChildrenAttribute),
                sheets: []
            )
        }
        return NodeSnapshot(
            role: extractString(arr[0]),
            subrole: extractString(arr[1]),
            title: extractString(arr[2]),
            desc: extractString(arr[3]),
            identifier: extractString(arr[4]),
            value: extractString(arr[5]),
            enabled: extractBool(arr[6], defaultVal: true),
            visibleChildren: extractElements(arr[7]),
            children: extractElements(arr[8]),
            sheets: extractElements(arr[9])
        )
    }

    static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success else { return nil }
        return value
    }

    static func stringAttr(_ element: AXUIElement, _ attribute: String) -> String? {
        guard let val = copyAttribute(element, attribute) else { return nil }
        if let str = val as? String { return str }
        if let attrStr = val as? NSAttributedString { return attrStr.string }
        return nil
    }

    static func boolAttr(_ element: AXUIElement, _ attribute: String) -> Bool? {
        guard let val = copyAttribute(element, attribute) else { return nil }
        if let num = val as? NSNumber { return num.boolValue }
        return nil
    }

    static func elementAttr(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let val = copyAttribute(element, attribute),
              CFGetTypeID(val) == AXUIElementGetTypeID() else {
            return nil
        }
        return (val as! AXUIElement)
    }

    static func elementsAttr(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        guard let val = copyAttribute(element, attribute),
              let arr = val as? [AnyObject] else {
            return []
        }
        return extractElements(arr as AnyObject)
    }

    static func actionNames(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        let err = AXUIElementCopyActionNames(element, &names)
        guard err == .success, let list = names as? [String] else { return [] }
        return list
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard let posVal = copyAttribute(element, kAXPositionAttribute),
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              let sizeVal = copyAttribute(element, kAXSizeAttribute),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        let ok1 = AXValueGetValue(posVal as! AXValue, .cgPoint, &pos)
        let ok2 = AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
        return (ok1 && ok2) ? CGRect(origin: pos, size: size) : nil
    }

    static func role(_ element: AXUIElement) -> String { stringAttr(element, kAXRoleAttribute) ?? "" }
    static func subrole(_ element: AXUIElement) -> String { stringAttr(element, kAXSubroleAttribute) ?? "" }
    static func roleDesc(_ element: AXUIElement) -> String { stringAttr(element, kAXRoleDescriptionAttribute) ?? "" }
    static func title(_ element: AXUIElement) -> String { stringAttr(element, kAXTitleAttribute) ?? "" }
    static func desc(_ element: AXUIElement) -> String { stringAttr(element, kAXDescriptionAttribute) ?? "" }
    static func identifier(_ element: AXUIElement) -> String { stringAttr(element, kAXIdentifierAttribute) ?? "" }
    static func help(_ element: AXUIElement) -> String { stringAttr(element, kAXHelpAttribute) ?? "" }
    static func valueText(_ element: AXUIElement) -> String { stringAttr(element, kAXValueAttribute) ?? "" }
    static func isEnabled(_ element: AXUIElement) -> Bool { boolAttr(element, kAXEnabledAttribute) ?? true }

    static func normalizeText(_ text: String, maxLength: Int? = nil) -> String {
        let collapsed = text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let maxLength = maxLength, collapsed.count > maxLength {
            let idx = collapsed.index(collapsed.startIndex, offsetBy: maxLength)
            return String(collapsed[..<idx]) + "...(truncated)"
        }
        return collapsed
    }

    /// 剥离 macOS / SwiftUI 附加在 AXDescription 末尾的快捷键说明（如 "允许，键盘快捷键为 Command Return" -> "允许"）
    static func stripShortcutSuffix(_ raw: String) -> String {
        let clean = normalizeText(raw)
        guard !clean.isEmpty else { return "" }
        let patterns = [
            #"(?i)\s*[，,]\s*(?:键盘快捷键为|快捷键为|键盘快捷键|快捷键|(?:keyboard\s+)?shortcut(?:\s+is)?\b).*$"#,
            #"\s*[\(（][⌘⌥⌃⇧↩⏎⎋\sA-Za-z0-9+]+[\)）]$"#
        ]
        var result = clean
        for p in patterns {
            result = result.replacingOccurrences(of: p, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }

    static func matchTargetTitle(_ rawLabel: String, in targetLowerSet: Set<String>) -> String? {
        let clean = normalizeText(SecurityPolicy.normalizeQuotes(rawLabel))
        guard !clean.isEmpty else { return nil }
        if targetLowerSet.contains(clean.lowercased()) { return clean }
        let stripped = stripShortcutSuffix(clean)
        if !stripped.isEmpty && targetLowerSet.contains(stripped.lowercased()) {
            return stripped
        }
        return nil
    }

    static func hasShortcutSuffix(_ rawLabel: String) -> Bool {
        let clean = normalizeText(rawLabel)
        guard !clean.isEmpty else { return false }
        let stripped = stripShortcutSuffix(clean)
        return !stripped.isEmpty && stripped != clean
    }

    /// 判断同容器内的相邻按钮是否为「取消 / 拒绝 / 停止 / 稍后」等确认卡副按钮
    static func isSecondaryOrCancelButtonLabel(_ rawLabel: String) -> Bool {
        let clean = normalizeText(SecurityPolicy.normalizeQuotes(rawLabel))
        guard !clean.isEmpty else { return false }
        let lowFull = clean.lowercased()
        if lowFull.contains("escape") || lowFull.contains("⎋") {
            return true
        }
        let stripped = stripShortcutSuffix(clean).lowercased()
        let secondaryLabels: Set<String> = [
            "取消", "cancel", "拒绝", "deny", "不允许", "don't allow", "dont allow",
            "停止", "stop", "不，谢谢", "不用了", "no thanks", "no, thanks",
            "以后再说", "稍后", "not now", "later", "关闭", "close",
            "忽略", "dismiss", "中止", "abort", "返回", "go back",
            "管理失败备份提醒", "管理提醒", "manage alerts", "manage alerts for failed backups",
            "更改设置", "open settings"
        ]
        return secondaryLabels.contains(stripped)
    }

    /// 判断任意窗口标题是否匹配目标会话名（兼容 "Gemini - <会话>" / "Gemini — <会话>" / 纯标题）
    static func windowTitleMatchesConversation(convTitle: String, windowTitles: [String]) -> Bool {
        let target = convTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return false }
        for wt in windowTitles {
            let low = normalizeText(wt).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if low == target || low.hasSuffix(" - \(target)") || low.hasSuffix(" — \(target)") {
                return true
            }
        }
        return false
    }

    /// 激活侧边栏对话条目：优先 AXPress；针对 SwiftUI NSOutlineView 实际切换成功但返回 -25205/-25204 的场景，通过窗口标题与行选中态二次核实是否已生效，避免误判失败引发来回抢切
    static func activateSidebarItem(
        _ element: AXUIElement,
        expectedTitle: String? = nil,
        windowTitlesProvider: (() -> [String])? = nil
    ) -> AXError {
        let beforeTitles = windowTitlesProvider?() ?? []

        var rowElem: AXUIElement? = nil
        var outlineElem: AXUIElement? = nil
        var resolvedAncestors = false
        func ensureAncestors() {
            guard !resolvedAncestors else { return }
            resolvedAncestors = true
            var cur: AXUIElement? = elementAttr(element, kAXParentAttribute)
            var hops = 0
            while let parent = cur, hops < 6 {
                let r = role(parent)
                if r == "AXRow" && rowElem == nil {
                    rowElem = parent
                } else if r == "AXOutline" {
                    outlineElem = parent
                    break
                } else if r == "AXScrollArea" || r == "AXWindow" {
                    break
                }
                cur = elementAttr(parent, kAXParentAttribute)
                hops += 1
            }
        }

        func didSwitchEffectively(maxWaitChecks: Int) -> Bool {
            for attempt in 0..<max(1, maxWaitChecks) {
                if attempt > 0 {
                    usleep(80_000)
                }
                if let titles = windowTitlesProvider?() {
                    if let exp = expectedTitle, !exp.isEmpty {
                        if windowTitleMatchesConversation(convTitle: exp, windowTitles: titles) {
                            return true
                        }
                    } else if !beforeTitles.isEmpty && !titles.isEmpty && titles != beforeTitles {
                        return true
                    }
                }
                if let row = rowElem, boolAttr(row, kAXSelectedAttribute) == true {
                    return true
                }
            }
            return false
        }

        let err = AXUIElementPerformAction(element, kAXPressAction as CFString)
        if err == .success { return .success }

        // SwiftUI 侧边栏在视图重建或主线程繁忙时经常「已实际切页，但 AXPress 返回 -25205/-25204」
        ensureAncestors()
        if didSwitchEffectively(maxWaitChecks: 4) {
            return .success
        }

        if let row = rowElem {
            if AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success ||
               didSwitchEffectively(maxWaitChecks: 2) {
                return .success
            }
            if let outline = outlineElem {
                if AXUIElementSetAttributeValue(outline, kAXSelectedRowsAttribute as CFString, [row] as CFArray) == .success ||
                   didSwitchEffectively(maxWaitChecks: 2) {
                    return .success
                }
            }
            if AXUIElementPerformAction(row, kAXPressAction as CFString) == .success ||
               didSwitchEffectively(maxWaitChecks: 3) {
                return .success
            }
        }
        return err
    }

    /// 判断按钮是否为 Gemini 侧边栏折叠/展开按钮（支持中英文全部官方无障碍标签）
    static func isSidebarToggleButton(identifier: String, description: String, title: String) -> Bool {
        if identifier == "sidebar_toggle" { return true }
        let combined = normalizeText(!description.isEmpty ? description : title).lowercased()
        guard !combined.isEmpty else { return false }
        let matches = [
            "toggle sidebar", "show sidebar", "hide sidebar", "close sidebar", "open sidebar", "expand sidebar",
            "打开/关闭边栏", "显示边栏", "隐藏边栏", "关闭边栏", "展开边栏", "打开边栏"
        ]
        return matches.contains { combined.contains($0) }
    }

    /// 判断聊天区文本是否为 Gemini 异常/中断/配额耗尽横幅（中英文官方模板，只提醒不点重试）
    static func isChatErrorBanner(_ rawText: String) -> Bool {
        let clean = normalizeText(SecurityPolicy.normalizeQuotes(rawText))
        guard !clean.isEmpty, clean.count <= 140 else { return false }
        let low = clean.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".。!！"))
        let exactMatches: Set<String> = [
            "something went wrong",
            "sorry, something went wrong",
            "something went wrong. try again",
            "something went wrong. please try again",
            "出了点问题",
            "抱歉，出了点问题",
            "出了点问题。请重试",
            "无法连接。请重试"
        ]
        if exactMatches.contains(low) { return true }
        let containsMatches = [
            "your connection was interrupted",
            "an error occurred",
            "network error. please check your connection",
            "too many requests. please try again later",
            "you've reached your current usage limit",
            "you've reached your usage limit",
            "your task couldn't be completed",
            "unable to connect to server",
            "连接已中断，请重试",
            "网络连接已中断",
            "网络连接错误",
            "网络连接失败",
            "出现错误，请重试",
            "提交的请求数量过多",
            "已达到当前用量限额",
            "任务无法完成",
            "无法关联服务器"
        ]
        return containsMatches.contains { low.contains($0) }
    }

    /// 解析任意侧边栏会话条目（中英文全兼容：返回 cleanTitle + 是否带红旗 + 是否报错标题 + 是否正在进行中 + 是否蓝点准备就绪）
    static func parseSidebarConversation(identifier: String, description: String, title: String) -> (title: String, isFlagged: Bool, isError: Bool, isInProgress: Bool, isReady: Bool)? {
        guard identifier.hasPrefix("sidebar.conversation.") else { return nil }
        let raw = normalizeText(!description.isEmpty ? description : title)
        guard !raw.isEmpty else { return nil }

        // 检测 Gemini 侧边栏「进行中 / In progress」与蓝点「准备就绪 / Ready / 未读」状态（须在剥离后缀前检测）
        let inProgressPattern = #"(?i)[，,]\s*(?:进行中|正在进行|in\s+progress)(?:$|[，,:：])"#
        let matchedInProgress = (raw.range(of: inProgressPattern, options: .regularExpression) != nil)
        let readyPattern = #"(?i)[，,]\s*(?:准备就绪|已就绪|ready|unread|未读)(?:$|[，,:：])"#
        let matchedReady = (raw.range(of: readyPattern, options: .regularExpression) != nil)

        // 支持多种 Gemini 侧边栏红旗与状态徽章组合（如："Task", Needs attention / "Task", Pinned, Needs attention / “任务”，需要注意，正在等待输入）
        let flagDetectPatterns = [
            #"[，,]\s*(?:需要注意|需要您的注意|需要你处理|等待批准|等待输入|需要输入内容)(?:$|[，,:：])"#,
            #"(?i)[，,]\s*(?:needs\s+(?:your\s+)?attention|requires\s+attention|attention\s+needed|awaiting\s+approval|needs\s+input)(?:$|[，,:：])"#,
            #"(?i)^(?:needs\s+input|需要输入内容)\s*[:：]"#
        ]
        var matchedFlag = false
        for p in flagDetectPatterns {
            if raw.range(of: p, options: .regularExpression) != nil {
                matchedFlag = true
                break
            }
        }

        // 剥离红旗、外层引号及侧边栏状态后缀（兼容 “标题，已固定”，需要注意 这种后缀嵌套在引号内的情况）
        var cleanTitle = raw
        let stripSuffixPatterns = [
            #"(?i)\s*[，,]\s*(?:needs\s+(?:your\s+)?attention|requires\s+attention|attention\s+needed|awaiting\s+approval|needs\s+input)(?:\s*[，,].*)?$"#,
            #"\s*[，,]\s*(?:需要注意|需要您的注意|需要你处理|等待批准|等待输入|需要输入内容)(?:\s*[，,].*)?$"#,
            #"(?i)\s*[，,]\s*(?:pinned|on\s+this\s+mac|in\s+progress|ready|unread)$"#,
            #"\s*[，,]\s*(?:已固定|进行中|准备就绪|已就绪|未读)$"#
        ]
        let quotePairs: [(Character, Character)] = [("“", "”"), ("\"", "\""), ("「", "」")]
        var changed = true
        var guardLoop = 0
        while changed && guardLoop < 6 {
            changed = false
            guardLoop += 1
            for p in stripSuffixPatterns {
                let next = cleanTitle.replacingOccurrences(of: p, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if next != cleanTitle {
                    cleanTitle = next
                    changed = true
                }
            }
            for (l, r) in quotePairs {
                if cleanTitle.first == l && cleanTitle.last == r && cleanTitle.count >= 2 {
                    cleanTitle = String(cleanTitle.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                }
            }
        }
        let finalTitle = cleanTitle.isEmpty ? raw : cleanTitle
        let low = SecurityPolicy.normalizeQuotes(finalTitle).lowercased()
        let isError =
            low.contains("something went wrong") ||
            low.contains("error occurred") ||
            low.contains("error message") ||
            low.contains("couldn't be completed") ||
            low.contains("task failed") ||
            low.contains("出了点问题") ||
            low.contains("发生错误") ||
            low.contains("出错了") ||
            low.contains("任务无法完成")
        return (finalTitle, matchedFlag, isError, matchedInProgress, matchedReady)
    }

    /// 判断按钮是否为 Gemini 侧边栏带红色旗帜（需要批准/需要注意）的会话，返回清理后的会话标题
    static func parseFlaggedConversationTitle(identifier: String, description: String, title: String) -> String? {
        guard let parsed = parseSidebarConversation(identifier: identifier, description: description, title: title),
              parsed.isFlagged else { return nil }
        return parsed.title
    }

    /// 尝试把指定 AXScrollArea 滚动到底部（不移动鼠标，直接设置垂直 AXScrollBar 的 AXValue=1.0）
    @discardableResult
    static func scrollAreaToBottom(_ scrollArea: AXUIElement) -> Bool {
        let kids = elementsAttr(scrollArea, kAXChildrenAttribute)
        for child in kids {
            if role(child) == "AXScrollBar" {
                let orient = stringAttr(child, kAXOrientationAttribute) ?? ""
                var isVertical = orient == "AXVerticalOrientation"
                if !isVertical, let f = frame(child), f.height > f.width {
                    isVertical = true
                }
                if isVertical {
                    let curVal = (copyAttribute(child, kAXValueAttribute) as? NSNumber)?.doubleValue ?? 0.0
                    if curVal < 0.98 {
                        let err = AXUIElementSetAttributeValue(child, kAXValueAttribute as CFString, NSNumber(value: 1.0))
                        return err == .success
                    }
                }
            }
        }
        return false
    }

    static func prioritizedChildren(from snap: NodeSnapshot, forceFullTailForScroll: Bool = false) -> [AXUIElement] {
        var result: [AXUIElement] = []
        var seen = Set<AXElementBox>()

        for s in snap.sheets {
            let b = AXElementBox(element: s)
            if !seen.contains(b) {
                seen.insert(b)
                result.append(s)
            }
        }

        let isScrollContainer = (
            snap.role == "AXScrollArea" || snap.role == "AXList" ||
            snap.role == "AXTable" || snap.role == "AXOutline"
        )
        let baseKids: [AXUIElement]
        if forceFullTailForScroll && snap.role == "AXScrollArea" {
            // 刚切入红旗会话且首轮未见按钮时，直接查 AXChildren 覆盖可能滚出视口的底部确认卡片
            baseKids = snap.children
        } else {
            baseKids = (isScrollContainer && !snap.visibleChildren.isEmpty) ? snap.visibleChildren : snap.children
        }

        // 侧边栏 AXOutline 正序读最新对话；AXSplitGroup 与主聊天区倒序扫描，确保优先命中主聊天区底部审批卡片（避免高负载下被侧边栏吃满时间预算而饿死点击）
        let orderedKids: [AXUIElement] = (snap.role == "AXOutline") ? baseKids : Array(baseKids.reversed())
        for c in orderedKids {
            let b = AXElementBox(element: c)
            if !seen.contains(b) {
                seen.insert(b)
                result.append(c)
            }
        }
        return result
    }

    static func resolvedButtonLabel(_ button: AXUIElement, snap: NodeSnapshot? = nil) -> (label: String, source: String) {
        let t = normalizeText(snap?.title ?? title(button))
        if !t.isEmpty { return (t, "AXTitle") }

        let d = normalizeText(snap?.desc ?? desc(button))
        if !d.isEmpty { return (d, "AXDescription") }

        let v = normalizeText(snap?.value ?? valueText(button))
        if !v.isEmpty { return (v, "AXValue") }

        if let titleUI = elementAttr(button, kAXTitleUIElementAttribute) {
            let tv = normalizeText(valueText(titleUI).isEmpty ? title(titleUI) : valueText(titleUI))
            if !tv.isEmpty { return (tv, "AXTitleUIElement") }
        }

        var childParts: [String] = []
        var visited = Set<AXElementBox>()
        var count = 0
        func walk(_ el: AXUIElement, depth: Int) {
            guard depth <= 5, count < 24 else { return }
            let box = AXElementBox(element: el)
            guard !visited.contains(box) else { return }
            visited.insert(box)
            count += 1
            if depth > 0 {
                let s = fastWatchSnapshot(el)
                if s.role == "AXStaticText" {
                    let txt = normalizeText(!s.value.isEmpty ? s.value : (!s.title.isEmpty ? s.title : s.desc))
                    if !txt.isEmpty { childParts.append(txt) }
                    return
                }
                if depth < 5 {
                    for c in s.children {
                        walk(c, depth: depth + 1)
                        if count >= 24 { break }
                    }
                }
            } else {
                let kids = snap?.children ?? elementsAttr(el, kAXChildrenAttribute)
                for c in kids {
                    walk(c, depth: 1)
                    if count >= 24 { break }
                }
            }
        }
        walk(button, depth: 0)
        let combined = normalizeText(childParts.joined(separator: " "))
        if !combined.isEmpty { return (combined, "child:AXStaticText") }
        return ("", "none")
    }

    static func resolveClickableAncestor(from textElement: AXUIElement) -> (element: AXUIElement, role: String)? {
        if actionNames(textElement).contains(kAXPressAction as String) {
            return (textElement, "AXStaticText")
        }
        var current: AXUIElement? = elementAttr(textElement, kAXParentAttribute)
        var depth = 0
        while let parent = current, depth < 4 {
            let r = role(parent)
            if r == "AXWindow" || r == "AXApplication" || r == "AXScrollArea" || r == "AXSplitGroup" || r == "AXWebArea" {
                break
            }
            if DIRECT_BUTTON_ROLES.contains(r) {
                return (parent, r)
            }
            if r == "AXGroup" {
                let actions = actionNames(parent)
                if actions.contains(kAXPressAction as String) {
                    let kids = elementsAttr(parent, kAXChildrenAttribute)
                    if kids.count <= 8 {
                        return (parent, r)
                    }
                }
            }
            current = elementAttr(parent, kAXParentAttribute)
            depth += 1
        }
        return nil
    }

    private static let stuckKeysLock = NSLock()
    private static var baselineStuckKeys: Set<CGKeyCode> = []
    private static var baselineInitialized = false
    private static let voiceLock = NSLock()
    private static var micActiveSince: Date? = nil
    private static var lastVoiceActiveAt: Date? = nil
    private static let keyboardEventTypes: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
    // 仅检测主动按住的修饰键（排除 CapsLock 与小键盘锁定标志）
    private static let activeModifierMask: CGEventFlags = [
        .maskShift,
        .maskControl,
        .maskAlternate,
        .maskCommand,
        .maskSecondaryFn
    ]
    // 全量 0..<128 物理键码（含 Fn=63、CapsLock=57、左右 Option/Command/Shift/Control），
    // 通过 HID 硬件态 + baselineStuckKeys 自校准检测：即使语音输入法用 CGEventTap 吞掉了按键事件，仍可 100% 检出物理按住。
    private static let allScannableKeyCodes: [CGKeyCode] = (0..<128).map { CGKeyCode($0) }

    /// 获取距离最近一次全局键盘事件（按键按下、抬起、修饰键变化）的秒数
    static func secondsSinceLastKeyboardInput() -> TimeInterval {
        var minIdle: TimeInterval = .greatestFiniteMagnitude
        for ev in keyboardEventTypes {
            let s = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: ev)
            if s >= 0 && s < minIdle {
                minIdle = s
            }
        }
        return minIdle == .greatestFiniteMagnitude ? 9999.0 : minIdle
    }

    /// 检测本机任意音频输入设备（麦克风）当前是否正在录音（捕获语音输入法/听写说话态）
    static func isAnyMicrophoneInputRunning() -> Bool {
        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &devicesAddr, 0, nil, &size) == noErr,
              size > 0 else {
            return false
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &devicesAddr, 0, nil, &size, &devices) == noErr else {
            return false
        }
        for dev in devices {
            var inStreamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var inSize: UInt32 = 0
            if AudioObjectGetPropertyDataSize(dev, &inStreamAddr, 0, nil, &inSize) != noErr || inSize == 0 {
                continue
            }
            var runAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var running: UInt32 = 0
            var runSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(dev, &runAddr, 0, nil, &runSize, &running) == noErr && running != 0 {
                return true
            }
        }
        return false
    }

    /// 检测屏幕上是否存在语音输入法/听写悬浮窗（辅助区分语音输入与长时语音会议）
    private static func hasVisibleVoiceInputOverlay() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for w in list {
            let owner = ((w[kCGWindowOwnerName as String] as? String) ?? "").lowercased()
            if owner.contains("doubaoime") || owner.contains("dictation") || owner.contains("superwhisper") || owner.contains("typeless") || owner.contains("wispr") {
                if let bounds = w[kCGWindowBounds as String] as? [String: Any],
                   let bw = bounds["Width"] as? Double,
                   let bh = bounds["Height"] as? Double,
                   bw >= 20, bh >= 16 {
                    return true
                }
            }
        }
        return false
    }

    /// 语音输入防打扰护栏：麦克风正在录音（单段 <= 3 分钟，或可见语音输入悬浮窗）及结束说话后 graceSeconds 秒内（等待语音转文字上屏）均返回 true
    static func isVoiceInputActive(graceSeconds: TimeInterval = 5.0) -> Bool {
        let now = Date()
        let micRunning = isAnyMicrophoneInputRunning()
        let overlayVisible = hasVisibleVoiceInputOverlay()

        voiceLock.lock()
        defer { voiceLock.unlock() }
        if micRunning {
            if micActiveSince == nil {
                micActiveSince = now
            }
            let duration = now.timeIntervalSince(micActiveSince!)
            if duration <= 180.0 || overlayVisible {
                lastVoiceActiveAt = now
                return true
            }
            return false
        }
        micActiveSince = nil
        if overlayVisible {
            lastVoiceActiveAt = now
            return true
        }
        if let last = lastVoiceActiveAt, now.timeIntervalSince(last) < max(0.0, graceSeconds) {
            return true
        }
        return false
    }

    private static func probeRawPressedKeys() -> Set<CGKeyCode> {
        var pressed = Set<CGKeyCode>()
        for code in allScannableKeyCodes {
            if CGEventSource.keyState(.hidSystemState, key: code) {
                pressed.insert(code)
            }
        }
        return pressed
    }

    /// 自校准硬件幽灵粘滞键（如长期常置 true 的小键盘键码），防止错误永久锁死自动点击；
    /// 若某键之后恢复 false，会自动从基线移除，确保真实长按（含 Fn / CapsLock / 右 Option 等语音按住键）100% 生效。
    private static func inspectActiveKeys() -> (active: Set<CGKeyCode>, stuckBaseline: Set<CGKeyCode>) {
        let kbIdle = secondsSinceLastKeyboardInput()
        let rawPressed = probeRawPressedKeys()
        let micRunning = isAnyMicrophoneInputRunning()
        stuckKeysLock.lock()
        defer { stuckKeysLock.unlock() }
        baselineStuckKeys = baselineStuckKeys.intersection(rawPressed)
        if !baselineInitialized {
            baselineStuckKeys.formUnion(rawPressed)
            baselineInitialized = true
        } else if kbIdle >= 60.0 && !micRunning && !rawPressed.isEmpty {
            baselineStuckKeys.formUnion(rawPressed)
        }
        let active = rawPressed.subtracting(baselineStuckKeys)
        return (active, baselineStuckKeys)
    }

    /// 返回当前校准出的幽灵粘滞键码 CSV（供子进程 swarm-window-launcher 继承校准基线）
    static func stuckKeyCodesCSV() -> String {
        let (_, baseline) = inspectActiveKeys()
        return baseline.sorted().map { String($0) }.joined(separator: ",")
    }

    /// 检测全局是否有任意按键正在被按住（含 Fn/Globe、CapsLock、左右 Option/Command/Shift/Control 及所有普通键）
    static func isAnyKeyActivelyHeld() -> Bool {
        let flags = CGEventSource.flagsState(.hidSystemState)
        if !flags.intersection(activeModifierMask).isEmpty {
            return true
        }
        let (activeKeys, _) = inspectActiveKeys()
        return !activeKeys.isEmpty
    }

    /// 全局键盘 + 语音输入静默护栏：无论当前前台是哪个 App，只要有按键按住、5 秒内有键盘动静、或正在语音说话/刚说完 5 秒内即返回 true
    static func isKeyboardActive(graceSeconds: TimeInterval = 5.0) -> Bool {
        if isAnyKeyActivelyHeld() {
            return true
        }
        if isVoiceInputActive(graceSeconds: graceSeconds) {
            return true
        }
        return secondsSinceLastKeyboardInput() < max(0.0, graceSeconds)
    }

    /// 快速检测目标应用当前打开窗口底部输入框是否已有未发送草稿（防用户停顿思考/语音上屏后页面被后台切走）
    static func hasUnsentComposerDraft(in windows: [AXUIElement]) -> Bool {
        let deadline = Date().addingTimeInterval(0.35)
        let prunedRoles: Set<String> = ["AXOutline", "AXScrollBar", "AXMenuBar", "AXToolbar", "AXSplitter", "AXColumn", "AXTable", "AXRow"]
        for win in windows {
            if Date() >= deadline { break }
            var stack: [(AXUIElement, Int)] = [(win, 0)]
            var visited = 0
            while let (node, depth) = stack.popLast() {
                visited += 1
                if visited > 320 || (visited % 12 == 0 && Date() >= deadline) { break }
                let role = AXHelper.role(node)
                if prunedRoles.contains(role) { continue }
                if role == "AXTextArea" {
                    var settable: DarwinBoolean = false
                    AXUIElementIsAttributeSettable(node, kAXValueAttribute as CFString, &settable)
                    if settable.boolValue {
                        let desc = AXHelper.desc(node).trimmingCharacters(in: .whitespacesAndNewlines)
                        let help = AXHelper.help(node).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !desc.isEmpty || !help.isEmpty {
                            let cur = AXHelper.valueText(node).trimmingCharacters(in: .whitespacesAndNewlines)
                            return !cur.isEmpty
                        }
                    }
                    continue
                }
                if depth < 14 {
                    let kids = AXHelper.elementsAttr(node, kAXChildrenAttribute)
                    for child in kids.suffix(12) {
                        stack.append((child, depth + 1))
                    }
                }
            }
        }
        return false
    }

    /// 获取距离最近一次任意键鼠/语音操作（含按键按住、麦克风语音说话、键盘按下/抬起、修饰键、鼠标/滚轮）的秒数
    static func secondsSinceLastUserInput() -> TimeInterval {
        if isAnyKeyActivelyHeld() || isVoiceInputActive(graceSeconds: 5.0) {
            return 0.0
        }
        let eventTypes: [CGEventType] = [
            .keyDown,
            .keyUp,
            .flagsChanged,
            .leftMouseDown,
            .leftMouseUp,
            .leftMouseDragged,
            .rightMouseDown,
            .rightMouseUp,
            .rightMouseDragged,
            .otherMouseDown,
            .mouseMoved,
            .scrollWheel
        ]
        var minIdle: TimeInterval = .greatestFiniteMagnitude
        for ev in eventTypes {
            let s = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: ev)
            if s >= 0 && s < minIdle {
                minIdle = s
            }
        }
        return minIdle == .greatestFiniteMagnitude ? 9999.0 : minIdle
    }

    /// 判断鼠标指针当前是否悬停在目标应用的任一窗口内（支持未激活窗口的滚轮浏览防打扰）
    static func isCursorOverAnyWindow(_ windows: [AXUIElement]) -> Bool {
        guard let mouseLoc = CGEvent(source: nil)?.location else { return false }
        for win in windows {
            if let f = frame(win), f.insetBy(dx: -16, dy: -16).contains(mouseLoc) {
                return true
            }
        }
        return false
    }

    private struct ContainerScan {
        let nonButton: [String]
        let all: [String]
        let visitedNodes: Int
        let totalNonButtonChars: Int
        let hasSecureField: Bool
        let hasEditableTextField: Bool
        let hitLimit: Bool
        let hasCollapsedDisclosure: Bool
        let hasSiblingCancelButton: Bool
    }

    /// 结构化提取按钮所在的语义父容器（仅限确认卡片 / Dialog，严禁跨入整窗或整段历史回答），保留完整文本并做转义解码与截断检测
    static func extractParentContext(for button: AXUIElement) -> ParentContext {
        var windowTitle = ""
        if let win = elementAttr(button, kAXWindowAttribute) {
            windowTitle = normalizeText(title(win), maxLength: 160)
        }

        var ancestors: [(element: AXUIElement, role: String, subrole: String, roleDesc: String, label: String)] = []
        var cur: AXUIElement? = elementAttr(button, kAXParentAttribute)
        while let parent = cur, ancestors.count < 8 {
            let r = role(parent)
            if r == "AXApplication" { break }
            let sr = subrole(parent)
            let rd = roleDesc(parent).lowercased()
            let lbl = normalizeText(!desc(parent).isEmpty ? desc(parent) : title(parent))
            ancestors.append((parent, r, sr, rd, lbl))
            if r == "AXToolbar" || r == "AXRow" || r == "AXCell" || r == "AXWindow" || r == "AXWebArea" || r == "AXSplitGroup" || r == "AXScrollArea" {
                break
            }
            cur = elementAttr(parent, kAXParentAttribute)
        }

        let insideToolbar = ancestors.contains { a in
            a.role == "AXToolbar" || a.role == "AXTabGroup" || a.subrole == "AXTabButton"
        }
        let insideTurnNavigation = ancestors.contains { a in
            let low = a.label.lowercased()
            return low.contains("对话轮次导航") || low.contains("turn navigation") || low.contains("conversation turn")
        }
        let dialogAncestor = ancestors.first { a in
            a.role == "AXSheet" || a.role == "AXPopover" ||
            a.subrole == "AXDialog" || a.subrole == "AXApplicationDialog" || a.subrole == "AXSystemDialog" || a.subrole == "AXAlert" ||
            a.roleDesc.contains("dialog") || a.roleDesc.contains("alert") || a.roleDesc.contains("popover") || a.roleDesc.contains("sheet")
        }
        let insideDialogOrSheet = (dialogAncestor != nil)

        var bestScan: ContainerScan? = nil

        if insideToolbar || insideTurnNavigation {
            bestScan = nil
        } else if let dialog = dialogAncestor {
            bestScan = collectContainerTexts(from: dialog.element, maxDepth: 6, maxNodes: 220, maxChars: 64000, excludingButton: button)
        } else {
            for a in ancestors {
                // 严禁把整扇窗口、分栏容器、主滚动区或网页根容器当成单个按钮的卡片上下文
                if a.role == "AXWindow" || a.role == "AXWebArea" || a.role == "AXSplitGroup" || a.role == "AXScrollArea" || a.role == "AXToolbar" {
                    break
                }
                let probe = collectContainerTexts(from: a.element, maxDepth: 5, maxNodes: 180, maxChars: 64000, excludingButton: button)
                if !probe.nonButton.isEmpty && probe.visitedNodes < 180 {
                    bestScan = probe
                    // 一旦定位到具备完整说明文本的最小确认卡片容器，立即停止上爬，避免吞入同轮 AI 正文（AXRow/AXHostingView）导致误报
                    if !a.label.isEmpty || probe.nonButton.count >= 2 || probe.totalNonButtonChars >= 20 || a.role == "AXRow" || a.role == "AXCell" {
                        break
                    }
                } else if bestScan == nil && probe.visitedNodes < 180 {
                    bestScan = probe
                } else if probe.visitedNodes >= 180 {
                    if bestScan == nil || (bestScan?.nonButton.isEmpty ?? true) {
                        bestScan = probe
                    }
                    break
                }
                if a.role == "AXRow" || a.role == "AXCell" {
                    break
                }
            }
        }

        let finalScan = bestScan ?? ContainerScan(
            nonButton: [],
            all: [],
            visitedNodes: 0,
            totalNonButtonChars: 0,
            hasSecureField: false,
            hasEditableTextField: false,
            hitLimit: false,
            hasCollapsedDisclosure: false,
            hasSiblingCancelButton: false
        )

        // 原始未截断卡片文本（不包含窗口标题，避免窗口标题误报污染）
        let rawNonButtonJoined = finalScan.nonButton.joined(separator: "\n")
        let decodedCardText = TextAnalyzer.decodeUnicodeEscapes(rawNonButtonJoined)
        let toolName = TextAnalyzer.extractToolName(from: decodedCardText)

        // 检测 UI 是否存在截断或折叠隐藏参数（区分真实 UI 省略号与 Python 代码中的 `...` 字面量）
        let hasEllipsisTruncation = finalScan.nonButton.contains { seg in
            seg.hasSuffix("…") || seg.contains("...(truncated)") || (seg.count > 80 && seg.hasSuffix("..."))
        }
        let appearsTruncated = finalScan.hitLimit || hasEllipsisTruncation || finalScan.hasCollapsedDisclosure

        var logParts: [String] = []
        if !windowTitle.isEmpty { logParts.append("[Window: \(windowTitle)]") }
        if let tn = toolName { logParts.append("[Tool: \(tn)]") }
        logParts.append(contentsOf: finalScan.all.map { TextAnalyzer.decodeUnicodeEscapes($0) })

        return ParentContext(
            windowTitle: windowTitle,
            toolName: toolName,
            nonButtonText: normalizeText(decodedCardText, maxLength: 64000),
            rawCardText: rawNonButtonJoined,
            decodedCardText: decodedCardText,
            displayTextForLog: normalizeText(logParts.joined(separator: " | "), maxLength: 360),
            hasSecureField: finalScan.hasSecureField,
            hasEditableTextField: finalScan.hasEditableTextField,
            appearsTruncated: appearsTruncated,
            hasCollapsedDisclosure: finalScan.hasCollapsedDisclosure,
            insideToolbar: insideToolbar,
            insideDialogOrSheet: insideDialogOrSheet,
            insideTurnNavigation: insideTurnNavigation,
            hasSiblingCancelOrSecondaryButton: finalScan.hasSiblingCancelButton
        )
    }

    private static func collectContainerTexts(
        from root: AXUIElement,
        maxDepth: Int,
        maxNodes: Int,
        maxChars: Int,
        excludingButton: AXUIElement? = nil
    ) -> ContainerScan {
        var nonButton: [String] = []
        var all: [String] = []
        var seen = Set<String>()
        var visited = Set<AXElementBox>()
        var nodeCount = 0
        var totalChars = 0
        var totalNonButtonChars = 0
        var hasSecureField = false
        var hasEditableTextField = false
        var hitLimit = false
        var hasCollapsedDisclosure = false
        var hasSiblingCancelButton = false

        func add(_ raw: String, isButton: Bool) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !seen.contains(trimmed) else { return }
            seen.insert(trimmed)
            if isButton {
                all.append("Btn(\(normalizeText(trimmed, maxLength: 80)))")
            } else {
                nonButton.append(trimmed)
                all.append(trimmed)
                totalNonButtonChars += trimmed.count
            }
            totalChars += trimmed.count
        }

        func dfs(_ elem: AXUIElement, depth: Int) {
            if nodeCount >= maxNodes || totalChars >= maxChars {
                hitLimit = true
                return
            }
            guard depth <= maxDepth else { return }
            let box = AXElementBox(element: elem)
            guard !visited.contains(box) else { return }
            visited.insert(box)
            nodeCount += 1

            var values: CFArray?
            let err = AXUIElementCopyMultipleAttributeValues(
                elem,
                contextScanAttrs,
                AXCopyMultipleAttributeOptions(rawValue: 0),
                &values
            )
            let r: String
            let sr: String
            let t: String
            let d: String
            let v: String
            let expandedRaw: AnyObject?
            let kids: [AXUIElement]
            if err == .success, let arr = values as? [AnyObject], arr.count == 7 {
                r = extractString(arr[0])
                sr = extractString(arr[1])
                t = extractString(arr[2])
                d = extractString(arr[3])
                v = extractString(arr[4])
                expandedRaw = arr[5]
                kids = extractElements(arr[6])
            } else {
                r = role(elem)
                sr = ""
                t = title(elem)
                d = desc(elem)
                v = valueText(elem)
                expandedRaw = nil
                kids = elementsAttr(elem, kAXChildrenAttribute)
            }

            if sr == "AXSecureTextField" || r == "AXSecureTextField" {
                hasSecureField = true
                return
            }

            // 检测折叠详情面板（如 AXDisclosureTriangle / Details 处于未展开状态）
            if r == "AXDisclosureTriangle" || sr == "AXDisclosureTriangle" {
                if let num = expandedRaw as? NSNumber, !num.boolValue {
                    hasCollapsedDisclosure = true
                }
            }

            if r == "AXTextField" {
                hasEditableTextField = true
            }

            if r == "AXStaticText" || r == "AXTextArea" || r == "AXTextField" || r == "AXHeading" {
                add(v, isButton: false)
                add(t, isButton: false)
                add(d, isButton: false)
            } else if r == "AXGroup" || r == "AXSheet" || r == "AXWebArea" || r == "AXScrollArea" {
                add(t, isButton: false)
                add(d, isButton: false)
            } else if DIRECT_BUTTON_ROLES.contains(r) {
                let lbl = !t.isEmpty ? t : (!d.isEmpty ? d : v)
                let isExcludedSelf = (excludingButton != nil && CFEqual(elem, excludingButton!))
                if !lbl.isEmpty {
                    add(lbl, isButton: true)
                    if !isExcludedSelf && isSecondaryOrCancelButtonLabel(lbl) {
                        hasSiblingCancelButton = true
                    }
                    let lowBtn = normalizeText(lbl).lowercased()
                    if lowBtn == "show details" || lowBtn == "see more" || lowBtn == "more details" ||
                       lowBtn == "show more" || lowBtn == "show more…" || lowBtn == "show more..." ||
                       lowBtn == "展开" || lowBtn == "更多详情" || lowBtn == "显示更多" || lowBtn == "显示更多…" {
                        hasCollapsedDisclosure = true
                    }
                }
                return
            }

            if depth < maxDepth {
                for child in kids {
                    dfs(child, depth: depth + 1)
                    if nodeCount >= maxNodes || totalChars >= maxChars {
                        hitLimit = true
                        break
                    }
                }
            }
        }

        dfs(root, depth: 0)
        return ContainerScan(
            nonButton: nonButton,
            all: all,
            visitedNodes: nodeCount,
            totalNonButtonChars: totalNonButtonChars,
            hasSecureField: hasSecureField,
            hasEditableTextField: hasEditableTextField,
            hitLimit: hitLimit,
            hasCollapsedDisclosure: hasCollapsedDisclosure,
            hasSiblingCancelButton: hasSiblingCancelButton
        )
    }

    // MARK: - Gemini 澄清提问多选卡片（ElicitationCardView）识别与首项提取

    enum ElicitationControlKind: Equatable {
        case option
        case nextStep
        case submit
        case nonOptionControl
    }

    struct ElicitationOptionCandidate {
        let element: AXUIElement
        let label: String
        let rawValue: String
        let isSelectedAttr: Bool
        let minY: CGFloat
        let orderIndex: Int
    }

    struct ElicitationCardInfo {
        let cardElement: AXUIElement
        let questionText: String
        let pageIndicator: String
        let options: [ElicitationOptionCandidate]
        let hasAnySelectedOption: Bool
        let nextButton: (element: AXUIElement, label: String)?
        let submitButton: (element: AXUIElement, label: String)?
        let hasSecureField: Bool
    }

    /// 匹配 Gemini ElicitationCardView 容器标签（ELICITATION_CARD_ACCESSIBILITY_LABEL）
    static func isElicitationCardContainerLabel(desc: String, title: String) -> Bool {
        let combined = normalizeText(!desc.isEmpty ? desc : title).lowercased()
        guard !combined.isEmpty else { return false }
        return combined.contains("clarifying questions") ||
            combined.contains("澄清问题") ||
            combined.contains("信息收集卡片")
    }

    /// 判断按钮是否为澄清提问卡片内的特征控件（用于不依赖外层英文无障碍标签时的结构反查）
    static func isElicitationCardTriggerControl(label: String, help: String) -> Bool {
        let lowLabel = stripShortcutSuffix(normalizeText(SecurityPolicy.normalizeQuotes(label))).lowercased()
        let lowHelp = normalizeText(help).lowercased()
        if lowHelp.contains("关闭信息收集卡片") || lowHelp.contains("dismiss elicitation") {
            return true
        }
        let triggers: Set<String> = [
            "添加其他回答", "add something else", "add another response", "add another answer",
            "上一个问题", "previous question", "下一个问题", "next question",
            "跳过", "skip"
        ]
        return triggers.contains(lowLabel)
    }

    /// 将澄清提问卡片内的可点击控件分类为：答案选项 / 下一题 / 提交 / 非选项辅助按钮
    static func classifyElicitationControl(label: String, help: String) -> ElicitationControlKind {
        let clean = stripShortcutSuffix(normalizeText(SecurityPolicy.normalizeQuotes(label)))
        let low = clean.lowercased()
        let lowHelp = normalizeText(help).lowercased()
        if low.isEmpty { return .nonOptionControl }

        if lowHelp.contains("关闭信息收集卡片") || lowHelp.contains("dismiss elicitation") ||
           lowHelp.contains("屏幕截图") || lowHelp.contains("screenshot") {
            return .nonOptionControl
        }

        if low == "提交" || low == "submit" {
            return .submit
        }
        if low == "下一题" || low == "next" {
            return .nextStep
        }

        let nonOptionExact: Set<String> = [
            "上一个问题", "previous question",
            "下一个问题", "next question",
            "关闭", "close",
            "跳过", "skip",
            "取消", "cancel",
            "添加其他回答", "add something else", "add another response", "add another answer", "something else",
            "添加选项", "add option",
            "你的回答", "your answer",
            "屏幕截图预览", "screenshot preview"
        ]
        if nonOptionExact.contains(low) {
            return .nonOptionControl
        }
        if low.hasPrefix("添加其他回答") || low.hasPrefix("add something else") ||
           low.hasPrefix("你的回答") || low.hasPrefix("your answer") {
            return .nonOptionControl
        }
        if isElicitationPageIndicator(clean) {
            return .nonOptionControl
        }
        return .option
    }

    static func isElicitationPageIndicator(_ text: String) -> Bool {
        let clean = normalizeText(text)
        guard !clean.isEmpty, clean.count <= 32 else { return false }
        let patterns = [
            #"^\d+\s*/\s*\d+$"#,
            #"^第\s*\d+\s*题（共\s*\d+\s*题）$"#,
            #"(?i)^question\s+\d+\s+of\s+\d+$"#
        ]
        return patterns.contains { clean.range(of: $0, options: .regularExpression) != nil }
    }

    static func isExplicitUnselectedValue(_ rawValue: String) -> Bool {
        let low = normalizeText(rawValue).lowercased()
        return low == "未选中" || low == "not selected" || low == "0" || low == "false"
    }

    static func isExplicitSelectedValue(_ rawValue: String) -> Bool {
        let low = normalizeText(rawValue).lowercased()
        return low == "已选中" || low == "已选定" || low == "selected" || low == "1" || low == "true"
    }

    /// 专门用于澄清提问选项的标签解析（跳过 AXValue 里的 "未选中"/"Not selected"，确保读出选项正文）
    private static func resolvedElicitationControlLabel(_ element: AXUIElement, snap: NodeSnapshot) -> String {
        let t = normalizeText(snap.title)
        if !t.isEmpty { return t }

        let d = normalizeText(snap.desc)
        if !d.isEmpty { return d }

        if let titleUI = elementAttr(element, kAXTitleUIElementAttribute) {
            let tv = normalizeText(valueText(titleUI).isEmpty ? title(titleUI) : valueText(titleUI))
            if !tv.isEmpty { return tv }
        }

        var childParts: [String] = []
        var visited = Set<AXElementBox>()
        var count = 0
        func walk(_ el: AXUIElement, depth: Int) {
            guard depth <= 5, count < 24 else { return }
            let box = AXElementBox(element: el)
            guard !visited.contains(box) else { return }
            visited.insert(box)
            count += 1
            if depth > 0 {
                let s = fastWatchSnapshot(el)
                if s.role == "AXStaticText" || s.role == "AXHeading" {
                    let txt = normalizeText(!s.value.isEmpty ? s.value : (!s.title.isEmpty ? s.title : s.desc))
                    if !txt.isEmpty { childParts.append(txt) }
                    return
                }
                if depth < 5 {
                    for c in s.children {
                        walk(c, depth: depth + 1)
                        if count >= 24 { break }
                    }
                }
            } else {
                for c in snap.children {
                    walk(c, depth: 1)
                    if count >= 24 { break }
                }
            }
        }
        walk(element, depth: 0)
        let combined = normalizeText(childParts.joined(separator: " "))
        if !combined.isEmpty { return combined }

        let v = normalizeText(snap.value)
        if !v.isEmpty && !isExplicitUnselectedValue(v) && !isExplicitSelectedValue(v) {
            return v
        }
        return ""
    }

    /// 从卡片内特征按钮反查外层 ElicitationCard AXGroup 容器
    static func findElicitationCardAncestor(from element: AXUIElement) -> AXUIElement? {
        var cur: AXUIElement? = elementAttr(element, kAXParentAttribute)
        var hops = 0
        var fallbackCandidate: AXUIElement? = nil
        while let parent = cur, hops < 5 {
            let r = role(parent)
            if r == "AXWindow" || r == "AXApplication" || r == "AXSplitGroup" || r == "AXScrollArea" || r == "AXToolbar" || r == "AXRow" {
                break
            }
            if r == "AXGroup" {
                let d = desc(parent)
                let t = title(parent)
                if isElicitationCardContainerLabel(desc: d, title: t) {
                    return parent
                }
                if fallbackCandidate == nil {
                    let kids = elementsAttr(parent, kAXChildrenAttribute)
                    if kids.count >= 2 && kids.count <= 40 {
                        fallbackCandidate = parent
                    }
                } else {
                    let kids = elementsAttr(parent, kAXChildrenAttribute)
                    if kids.count >= 3 && kids.count <= 40 {
                        fallbackCandidate = parent
                    }
                }
            }
            cur = elementAttr(parent, kAXParentAttribute)
            hops += 1
        }
        return fallbackCandidate
    }

    /// 解析澄清提问卡片：按屏幕从上到下顺序提取问题、页码、可选项（保证第 1 项为视觉顶部首项）、选中态及下一题/提交按钮
    static func inspectElicitationCard(_ cardElement: AXUIElement, requireSignature: Bool = false) -> ElicitationCardInfo? {
        var visited = Set<AXElementBox>()
        var nodeCount = 0
        let maxNodes = 180
        var hasSecureField = false
        var signatureHits = 0
        var pageIndicator = ""
        var textParts: [String] = []
        var seenText = Set<String>()
        var rawOptions: [ElicitationOptionCandidate] = []
        var nextBtn: (element: AXUIElement, label: String)? = nil
        var submitBtn: (element: AXUIElement, label: String)? = nil

        let rootDesc = desc(cardElement)
        let rootTitle = title(cardElement)
        if isElicitationCardContainerLabel(desc: rootDesc, title: rootTitle) {
            signatureHits += 2
        }

        func hasClickableDescendant(_ elem: AXUIElement, depth: Int) -> Bool {
            guard depth <= 3 else { return false }
            let kids = elementsAttr(elem, kAXChildrenAttribute)
            for k in kids {
                let kr = role(k)
                if DIRECT_BUTTON_ROLES.contains(kr) || kr == "AXCheckBox" || kr == "AXRadioButton" {
                    return true
                }
                if kr == "AXGroup" && hasClickableDescendant(k, depth: depth + 1) {
                    return true
                }
            }
            return false
        }

        func walk(_ elem: AXUIElement, depth: Int) {
            guard depth <= 8, nodeCount < maxNodes else { return }
            let box = AXElementBox(element: elem)
            guard !visited.contains(box) else { return }
            visited.insert(box)
            nodeCount += 1

            let snap = fastWatchSnapshot(elem)
            let r = snap.role
            let sr = subrole(elem)

            if r == "AXSecureTextField" || sr == "AXSecureTextField" {
                hasSecureField = true
                return
            }
            if r == "AXTextField" || r == "AXTextArea" {
                let p = normalizeText(stringAttr(elem, kAXPlaceholderValueAttribute) ?? snap.desc).lowercased()
                if p.contains("添加其他回答") || p.contains("add something else") || p.contains("你的回答") || p.contains("your answer") {
                    signatureHits += 1
                }
                return
            }

            let isDirectOptionControl = DIRECT_BUTTON_ROLES.contains(r) || r == "AXCheckBox" || r == "AXRadioButton"
            let isLeafPressableGroup = (depth > 0 && r == "AXGroup" && snap.enabled &&
                snap.children.count <= 8 &&
                actionNames(elem).contains(kAXPressAction as String) &&
                !hasClickableDescendant(elem, depth: 0))

            if isDirectOptionControl || isLeafPressableGroup {
                let h = help(elem)
                let lbl = resolvedElicitationControlLabel(elem, snap: snap)
                let lowLbl = stripShortcutSuffix(lbl).lowercased()
                if isElicitationCardTriggerControl(label: lbl, help: h) {
                    signatureHits += 1
                }
                if isExplicitUnselectedValue(snap.value) {
                    signatureHits += 1
                }

                guard snap.enabled else { return }
                switch classifyElicitationControl(label: lbl, help: h) {
                case .submit:
                    signatureHits += 1
                    submitBtn = (elem, lbl)
                case .nextStep:
                    signatureHits += 1
                    nextBtn = (elem, lbl)
                case .nonOptionControl:
                    if isElicitationPageIndicator(lbl) && pageIndicator.isEmpty {
                        pageIndicator = lbl
                        signatureHits += 1
                    } else if lowLbl == "跳过" || lowLbl == "skip" {
                        signatureHits += 1
                    }
                case .option:
                    let actions = actionNames(elem)
                    if actions.contains(kAXPressAction as String) {
                        let minY = frame(elem)?.minY ?? CGFloat(rawOptions.count * 40)
                        let selAttr = boolAttr(elem, kAXSelectedAttribute) ?? false
                        rawOptions.append(ElicitationOptionCandidate(
                            element: elem,
                            label: lbl,
                            rawValue: snap.value,
                            isSelectedAttr: selAttr,
                            minY: minY,
                            orderIndex: rawOptions.count
                        ))
                    }
                }
                return
            }

            if r == "AXStaticText" || r == "AXHeading" {
                let txt = normalizeText(!snap.value.isEmpty ? snap.value : (!snap.title.isEmpty ? snap.title : snap.desc))
                if !txt.isEmpty {
                    if isElicitationPageIndicator(txt) {
                        if pageIndicator.isEmpty { pageIndicator = txt }
                        signatureHits += 1
                    } else if !seenText.contains(txt) {
                        let lowTxt = txt.lowercased()
                        if lowTxt == "添加其他回答" || lowTxt == "add something else" {
                            signatureHits += 1
                        } else if !isElicitationCardContainerLabel(desc: txt, title: "") {
                            seenText.insert(txt)
                            textParts.append(txt)
                        }
                    }
                }
                return
            }

            // 保持自然正序遍历（确保选项顺序不颠倒）
            for child in snap.children {
                walk(child, depth: depth + 1)
                if nodeCount >= maxNodes { break }
            }
        }

        walk(cardElement, depth: 0)

        if requireSignature && signatureHits < 2 {
            return nil
        }

        // 按屏幕视觉 Y 坐标从上到下排序，确保 options[0] 绝对是第 1 个选项
        let sortedOptions = rawOptions.sorted { a, b in
            if abs(a.minY - b.minY) > 4.0 {
                return a.minY < b.minY
            }
            return a.orderIndex < b.orderIndex
        }

        let anyExplicitUnselected = sortedOptions.contains { isExplicitUnselectedValue($0.rawValue) }
        let hasAnySelected = sortedOptions.contains { opt in
            if opt.isSelectedAttr { return true }
            if isExplicitSelectedValue(opt.rawValue) { return true }
            if anyExplicitUnselected && opt.rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return false
        }

        let questionText = normalizeText(textParts.joined(separator: " | "), maxLength: 600)
        return ElicitationCardInfo(
            cardElement: cardElement,
            questionText: questionText,
            pageIndicator: pageIndicator,
            options: sortedOptions,
            hasAnySelectedOption: hasAnySelected,
            nextButton: nextBtn,
            submitButton: submitBtn,
            hasSecureField: hasSecureField
        )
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
            "connect folders"
        ]
        return writeHints.contains { low.contains($0) }
    }

    static func looksLikeReadOnlyTool(_ toolName: String) -> Bool {
        let low = SecurityPolicy.normalizeToolKey(toolName)
        let exactOrPrefixHints = [
            "read ", "view ", "list ", "find ", "search", "grep", "get ",
            "file info", "command status", "git status", "git diff", "git log", "git show", "git branch",
            "swarm ", "task ", "note ", "message send", "file lock"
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
            // 若编辑工具附带 Verify / command / cmd 执行字段，对该执行字段做完整危险命令扫描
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
            if let hit = matchDanger(in: context.decodedCardText) {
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

    /// 提取代码编辑工具附带的校验/执行命令字段（如 Verify / command / cmd 参数）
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

    private func matchDanger(in text: String) -> String? {
        guard !text.isEmpty else { return nil }
        let normalized = SecurityPolicy.normalizeQuotes(text)
        let lower = normalized.lowercased()
        for kw in allDangerousKeywords where !kw.isEmpty {
            let normKw = SecurityPolicy.normalizeQuotes(kw).lowercased()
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

// ============================================================================
// MARK: - 目标进程发现
// ============================================================================

func isBackgroundPluginOrHelperApp(_ app: NSRunningApplication, explicitTarget target: String) -> Bool {
    if app.activationPolicy == .prohibited {
        return true
    }
    let bundlePath = (app.bundleURL?.path ?? "").lowercased()
    let execPath = (app.executableURL?.path ?? "").lowercased()
    let execName = (app.executableURL?.lastPathComponent ?? "").lowercased()

    let forbiddenPathSegments = [
        ".appex",
        "/contents/plugins/",
        "/contents/helpers/",
        "/contents/xpcservices/",
        "/contents/frameworks/",
    ]
    for seg in forbiddenPathSegments {
        if bundlePath.contains(seg) || execPath.contains(seg) {
            return true
        }
    }

    if execName != target {
        let forbiddenExecHints = ["helper", "extension", "launcher", "crashpad", "xpc"]
        for hint in forbiddenExecHints {
            if execName.contains(hint) {
                return true
            }
        }
    }
    return false
}

func isEligibleTargetApp(_ app: NSRunningApplication, matching name: String) -> Bool {
    let target = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !target.isEmpty, !app.isTerminated else { return false }
    let localized = (app.localizedName ?? "").lowercased()
    let bundleId = (app.bundleIdentifier ?? "").lowercased()
    let execName = (app.executableURL?.lastPathComponent ?? "").lowercased()
    guard localized == target || bundleId == target || execName == target else { return false }
    return !isBackgroundPluginOrHelperApp(app, explicitTarget: target)
}

func findTargetApps(matching name: String) -> [NSRunningApplication] {
    let matches = NSWorkspace.shared.runningApplications.filter { app in
        isEligibleTargetApp(app, matching: name)
    }

    let regular = matches
        .filter { $0.activationPolicy == .regular }
        .sorted { $0.processIdentifier > $1.processIdentifier }
    if !regular.isEmpty { return regular }
    return matches.sorted { $0.processIdentifier > $1.processIdentifier }
}

func listRegularApps() -> [NSRunningApplication] {
    return NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular && !$0.isTerminated }
        .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
}

func runListApps() {
    print("当前运行中的桌面应用列表（可用于 --app 或 config.json 的 target_app_name）：")
    print(String(repeating: "-", count: 84))
    for app in listRegularApps() {
        let name = app.localizedName ?? "(unnamed)"
        let bid = app.bundleIdentifier ?? "(no-bundle-id)"
        let mark = SafetyGuard.isForbiddenProcess(app) ? " [安全禁止]" : ""
        print("PID: \(String(format: "%-6d", app.processIdentifier)) | Name: \(name) | BundleID: \(bid)\(mark)")
    }
}

// ============================================================================
// MARK: - --inspect 模式：批量 Dump UI 树、命中节点与分级安全预检
// ============================================================================

struct InspectedButton {
    let path: String
    let role: String
    let subrole: String
    let title: String
    let desc: String
    let identifier: String
    let enabled: Bool
    let resolvedLabel: String
    let labelSource: String
    let actions: [String]
    let toolName: String?
    let truncated: Bool
    let contextLog: String?
    let safety: SafetyDecision?
    let matchedTarget: Bool
}

func buildInspectReport(config: Config) -> (ok: Bool, report: String) {
    let startTime = Date()
    let maxWallSeconds: TimeInterval = 8.0
    var treeLines: [String] = []
    var headerLines: [String] = []
    var hitLines: [String] = []

    guard AXHelper.checkAccessibilityPermission(prompt: true) else {
        return (false, "[ERROR] 未获得 macOS 辅助功能权限。请在「系统设置 -> 隐私与安全性 -> 辅助功能」中勾选 GeminiAXBridge（或当前终端）后重试。")
    }

    let targetName = config.appName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !targetName.isEmpty else {
        var msg = ["[ERROR] 未设置目标应用名称。请通过 --app \"应用名\" 指定，或在 config.json 中填写 target_app_name。", "", "当前运行中的桌面应用："]
        for app in listRegularApps() {
            msg.append("  - \(app.localizedName ?? "(unnamed)") (\(app.bundleIdentifier ?? "N/A"))")
        }
        return (false, msg.joined(separator: "\n"))
    }

    let apps = findTargetApps(matching: targetName)
    guard let app = apps.first else {
        var msg = ["[ERROR] 未找到正在运行的目标应用: \"\(targetName)\"", "", "当前运行中的桌面应用："]
        for a in listRegularApps() {
            msg.append("  - \(a.localizedName ?? "(unnamed)") (\(a.bundleIdentifier ?? "N/A"))")
        }
        return (false, msg.joined(separator: "\n"))
    }

    let pid = app.processIdentifier
    headerLines.append("目标应用: \(app.localizedName ?? targetName) (PID=\(pid), BundleID=\(app.bundleIdentifier ?? "N/A"))")
    headerLines.append("运行模式: \(config.policy.mode)")

    let axRes = AXHelper.enableManualAccessibility(pid: pid, enableEnhancedUI: config.enableEnhancedUI)
    headerLines.append("设置 AXManualAccessibility=true 返回 AXError=\(axRes.manual.rawValue) (\(axRes.manual == .success ? "成功" : "非Chromium或已开启"))")
    if let enh = axRes.enhanced {
        headerLines.append("设置 AXEnhancedUserInterface=true 返回 AXError=\(enh.rawValue)")
    }

    if config.inspectWaitMs > 0 {
        Thread.sleep(forTimeInterval: Double(config.inspectWaitMs) / 1000.0)
    }

    let appElement = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(appElement, 0.8)

    let windows = AXHelper.elementsAttr(appElement, kAXWindowsAttribute)
    headerLines.append("检测到窗口数: \(windows.count)")

    let targetTitleSet = Set(config.buttonTitles.map {
        SecurityPolicy.normalizeQuotes($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    })
    let guardEngine = SafetyGuard(config: config)
    var buttons: [InspectedButton] = []
    var visited = Set<AXElementBox>()
    var nodeCount = 0
    var timedOut = false
    var contextEvaluatedCount = 0

    func dumpNode(_ element: AXUIElement, depth: Int, path: String) {
        guard depth <= config.maxDepth, nodeCount < config.maxNodes else { return }
        if Date().timeIntervalSince(startTime) > maxWallSeconds {
            timedOut = true
            return
        }
        let box = AXElementBox(element: element)
        guard !visited.contains(box) else { return }
        visited.insert(box)
        nodeCount += 1

        let snap = AXHelper.fullInspectSnapshot(element)
        let r = snap.role
        let sr = snap.subrole
        let t = AXHelper.normalizeText(snap.title, maxLength: 80)
        let d = AXHelper.normalizeText(snap.desc, maxLength: 80)
        let id = snap.identifier
        let v = AXHelper.normalizeText(snap.value, maxLength: 80)

        if !config.buttonsOnly {
            let indent = String(repeating: "  ", count: depth)
            var parts: [String] = [sr.isEmpty ? r : "\(r)(\(sr))"]
            if !snap.enabled { parts.append("[DISABLED]") }
            if !t.isEmpty { parts.append("title=\"\(t)\"") }
            if !d.isEmpty { parts.append("desc=\"\(d)\"") }
            if !id.isEmpty { parts.append("id=\"\(id)\"") }
            if !v.isEmpty && !DIRECT_BUTTON_ROLES.contains(r) { parts.append("val=\"\(v)\"") }
            treeLines.append("\(indent)• \(parts.joined(separator: " "))")
        }

        let exactTextHit =
            AXHelper.matchTargetTitle(t, in: targetTitleSet) != nil ||
            AXHelper.matchTargetTitle(d, in: targetTitleSet) != nil ||
            AXHelper.matchTargetTitle(v, in: targetTitleSet) != nil
        if exactTextHit {
            let acts = AXHelper.actionNames(element)
            hitLines.append("★ 命中目标文本节点: Path=\(path) | Role=\(r) | enabled=\(snap.enabled) | desc=\"\(d)\" | id=\"\(id)\" | actions=[\(acts.joined(separator: ","))]")
        }
        if let flaggedTitle = AXHelper.parseFlaggedConversationTitle(identifier: id, description: d, title: t) {
            hitLines.append("🚩 红旗待批准会话: title=\"\(flaggedTitle)\" | id=\"\(id)\" | desc=\"\(d)\"")
        }
        if r == "AXGroup" && AXHelper.isElicitationCardContainerLabel(desc: snap.desc, title: snap.title),
           let qCard = AXHelper.inspectElicitationCard(element, requireSignature: false) {
            let firstLabel = qCard.options.first?.label ?? "(无选项)"
            hitLines.append("❓ 澄清提问卡片: 页码=\"\(qCard.pageIndicator)\" | 选项数=\(qCard.options.count) | 已选=\(qCard.hasAnySelectedOption) | 首项=\"\(AXHelper.normalizeText(firstLabel, maxLength: 60))\" | 下一题=\(qCard.nextButton != nil) | 提交=\(qCard.submitButton != nil)")
        }

        let isBtnRole = DIRECT_BUTTON_ROLES.contains(r)
        if isBtnRole || (exactTextHit && FLEX_CLICKABLE_ROLES.contains(r)) {
            let resolved = isBtnRole
                ? AXHelper.resolvedButtonLabel(element, snap: snap)
                : (label: !t.isEmpty ? t : (!d.isEmpty ? d : v), source: "matchedText")
            let isTargetMatch = AXHelper.matchTargetTitle(resolved.label, in: targetTitleSet) != nil
            let acts = (isTargetMatch || buttons.count < 80) ? AXHelper.actionNames(element) : []

            var ctxLog: String? = nil
            var decision: SafetyDecision? = nil
            var toolName: String? = nil
            var truncated = false
            if (isTargetMatch && snap.enabled) || contextEvaluatedCount < 4 {
                let ctx = AXHelper.extractParentContext(for: element)
                ctxLog = ctx.displayTextForLog
                toolName = ctx.toolName
                truncated = ctx.appearsTruncated
                decision = guardEngine.evaluate(app: app, button: element, matchedTitle: resolved.label, context: ctx)
                contextEvaluatedCount += 1
            }

            buttons.append(InspectedButton(
                path: path,
                role: r,
                subrole: sr,
                title: t,
                desc: d,
                identifier: id,
                enabled: snap.enabled,
                resolvedLabel: resolved.label,
                labelSource: resolved.source,
                actions: acts,
                toolName: toolName,
                truncated: truncated,
                contextLog: ctxLog,
                safety: decision,
                matchedTarget: isTargetMatch
            ))
        }

        guard depth < config.maxDepth else { return }
        let kids = AXHelper.prioritizedChildren(from: snap)
        let effectiveKids = (r == "AXOutline" && kids.count > 35) ? Array(kids.prefix(35)) : kids
        for (idx, child) in effectiveKids.enumerated() {
            dumpNode(child, depth: depth + 1, path: "\(path) > child[\(idx)]")
            if nodeCount >= config.maxNodes || timedOut { break }
        }
    }

    for (idx, win) in windows.enumerated() {
        let winTitle = AXHelper.normalizeText(AXHelper.title(win), maxLength: 40)
        dumpNode(win, depth: 0, path: "AXWindow[\(idx)](\"\(winTitle)\")")
        if timedOut { break }
    }

    let elapsedMs = Int(Date().timeIntervalSince(startTime) * 1000)
    headerLines.append("扫描完成: 遍历 \(nodeCount) 个节点，耗时 \(elapsedMs)ms\(timedOut ? "（已达 8s 时限截断）" : "")")

    var out: [String] = headerLines
    out.append("\n==================== 命中目标标题 (\(config.buttonTitles.joined(separator: "/"))) 的节点 (\(hitLines.count) 个) ====================")
    if hitLines.isEmpty {
        out.append("(未发现命中目标标题的节点)")
    } else {
        out.append(contentsOf: hitLines)
    }

    out.append("\n==================== 按钮汇总 (\(buttons.count) 个，命中目标排前) ====================")
    let sortedButtons = buttons.sorted { ($0.matchedTarget ? 0 : 1) < ($1.matchedTarget ? 0 : 1) }
    for (i, btn) in sortedButtons.enumerated() {
        var block = """
        [\(i + 1)]\(btn.matchedTarget ? " ★MATCH" : "")\(btn.enabled ? "" : " [DISABLED]") Path: \(btn.path)
            AXRole: \(btn.role)\(btn.subrole.isEmpty ? "" : " (Subrole: \(btn.subrole))")
            AXTitle: "\(btn.title)" | AXDescription: "\(btn.desc)" | AXIdentifier: "\(btn.identifier)"
            解析标签: "\(btn.resolvedLabel)" (来源: \(btn.labelSource))
        """
        if let tn = btn.toolName {
            block += "\n    识别工具名: \"\(tn)\" | 截断/折叠检测: \(btn.truncated)"
        }
        if !btn.actions.isEmpty {
            block += "\n    AXActions: [\(btn.actions.joined(separator: ", "))]"
        }
        if let ctxLog = btn.contextLog {
            block += "\n    父容器上下文: \(ctxLog.isEmpty ? "(空)" : ctxLog)"
        }
        if let decision = btn.safety {
            block += "\n    安全预检: [\(decision.tier)] \(decision.allowed ? "PASS -> \(decision.reason)" : "BLOCK -> \(decision.reason)")"
        }
        out.append(block)
    }

    if !config.buttonsOnly {
        out.append("\n==================== UI 元素层级树（倒序优先底部/可见区） ====================")
        out.append(contentsOf: treeLines)
    }

    return (true, out.joined(separator: "\n"))
}

func runInspectCLI(config: Config) {
    let result = buildInspectReport(config: config)
    print(result.report)
    exit(result.ok ? 0 : 1)
}

// ============================================================================
// MARK: - 事件驱动 + 后台异步扫描器（含速率熔断、禁用按钮静默跳过与高危提醒）
// ============================================================================

struct RuntimeStats {
    var pressedCount: Int = 0
    var dryRunCount: Int = 0
    var blockedCount: Int = 0
    var switchedCount: Int = 0
    var swarmResumedCount: Int = 0
    var swarmWokenCount: Int = 0
    var swarmRespawnedCount: Int = 0
    var unreadAlertCount: Int = 0
    var rateLimitTripped: Bool = false
    var lastEventSummary: String = "暂无记录"
}

struct SidebarConversationInfo {
    let id: String
    let title: String
    let isFlagged: Bool
    let isError: Bool
    let isSelected: Bool
    let isInProgress: Bool
    let isReady: Bool
}

struct PendingReviewItem {
    let key: String
    let timestamp: Date
    let conversationId: String?
    let conversationTitle: String
    let toolName: String?
    let tier: String
    let reason: String
    let isErrorAlert: Bool
}

struct WatcherUISnapshot {
    var currentOpenId: String? = nil
    var currentOpenTitle: String = ""
    var titleById: [String: String] = [:]
    var sidebarCollapsed: Bool = false
    var quarantinedCount: Int = 0
}

private enum MatchOutcome {
    case acted
    case waitingDelay
    case coolingDown
    case blocked
    case skipped
}

private struct ActiveSwitchedConversation {
    let id: String
    let title: String
    let previousId: String?
    let previousTitle: String?
    let switchedAt: Date
    var scansAfterSwitch: Int
    var scrolledToBottom: Bool
}

private struct PendingReturnTarget {
    let id: String
    let title: String
    let readyAfter: Date
}

private func axObserverCallback(
    observer: AXObserver,
    element: AXUIElement,
    notification: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon = refcon else { return }
    let watcher = Unmanaged<AppWatcher>.fromOpaque(refcon).takeUnretainedValue()
    watcher.handleNotification(notification as String, element: element)
}

final class AppWatcher {
    let app: NSRunningApplication
    let pid: pid_t
    let appElement: AXUIElement
    private let config: Config
    private let safetyGuard: SafetyGuard
    private let swarmAutoResume = SwarmAutoResumeCoordinator()
    private let onEvent: (String, String, PendingReviewItem?) -> Void

    private let scanQueue = DispatchQueue(label: "com.gemini-forge.ax-bridge.scanner", qos: .userInitiated)
    private let uiLock = NSLock()
    private var uiSnapshot = WatcherUISnapshot()
    private var lastSidebarElements: [String: AXUIElement] = [:]
    private var lastSidebarToggleButton: AXUIElement? = nil
    private var cachedSidebarEntries: [SidebarConversationInfo] = []
    private var cachedSidebarIsPartial: Bool = false
    private var cachedSidebarUpdatedAt: Date = .distantPast
    private var cachedOpenId: String = ""
    private var cachedOpenTitle: String = ""

    private var observer: AXObserver?
    private var attachedElements = Set<AXElementBox>()
    private var pendingScanWorkItem: DispatchWorkItem?
    private var fallbackTimer: DispatchSourceTimer?

    private let scanStateLock = NSLock()
    private var scanScheduledOrRunning: Bool = false
    private var bridgeWaitersCount: Int = 0
    private var pendingRescanReason: String? = nil
    private var lastGlobalClickTime: Date = .distantPast
    private var lastSidebarSwitchTime: Date = .distantPast
    private var activeSwitchedConversation: ActiveSwitchedConversation? = nil
    private var pendingReturnTarget: PendingReturnTarget? = nil
    private var quarantinedConversations = Set<String>()
    private var flaggedFirstSeen: [String: Date] = [:]
    private var alertedKeys = Set<String>()
    private var hasSeededInitialErrors: Bool = false
    private var previouslyHadSidebar: Bool = false
    private var sidebarAutoExpandAttempts: Int = 0
    private var lastSidebarAutoExpandTime: Date = .distantPast
    private var clickTimestampsLastMinute: [Date] = []
    private var recentButtonClicks: [String: Date] = [:]
    private var consecutiveClicksByFingerprint: [String: (count: Int, lastAt: Date)] = [:]
    private var failedSwitchCooldown: [String: Date] = [:]
    private var recentBlockedLogs: [String: Date] = [:]
    private var pendingDelayedClicks: [String: Date] = [:]
    private var answeredElicitationQuestions: [String: Date] = [:]
    private var unflaggedStreakByConvId: [String: Int] = [:]
    private var lastVerboseScanLogTime: Date = .distantPast
    private var _isStopped: Bool = false

    private var isStopped: Bool {
        get {
            uiLock.lock()
            defer { uiLock.unlock() }
            return _isStopped
        }
        set {
            uiLock.lock()
            _isStopped = newValue
            uiLock.unlock()
        }
    }

    private let appNotifications: [String] = [
        kAXWindowCreatedNotification as String,
        kAXFocusedWindowChangedNotification as String,
        kAXMainWindowChangedNotification as String,
        kAXSheetCreatedNotification as String,
        kAXDrawerCreatedNotification as String,
        kAXLayoutChangedNotification as String,
        kAXTitleChangedNotification as String,
        kAXUIElementDestroyedNotification as String,
        "AXLiveRegionChanged",
        "AXLoadComplete"
    ]

    init(
        app: NSRunningApplication,
        config: Config,
        safetyGuard: SafetyGuard,
        onEvent: @escaping (String, String, PendingReviewItem?) -> Void
    ) {
        self.app = app
        self.pid = app.processIdentifier
        self.appElement = AXUIElementCreateApplication(pid)
        self.config = config
        self.safetyGuard = safetyGuard
        self.onEvent = onEvent
        AXUIElementSetMessagingTimeout(self.appElement, 0.5)
    }

    func resetRateLimit() {
        scanQueue.async { [weak self] in
            self?.clickTimestampsLastMinute.removeAll()
        }
    }

    func resetQuarantinedConversations() {
        scanQueue.async { [weak self] in
            guard let self = self else { return }
            self.quarantinedConversations.removeAll()
            self.activeSwitchedConversation = nil
            self.consecutiveClicksByFingerprint.removeAll()
            self.failedSwitchCooldown.removeAll()
            self.updateUISnapshot(currentOpenId: nil, currentOpenTitle: nil, titleById: nil, sidebarCollapsed: nil)
        }
    }

    func triggerSwarmResumeScanNow() {
        swarmAutoResume.requestImmediateScan()
        DispatchQueue.main.async { [weak self] in
            self?.scheduleScan(reason: "manual_swarm_resume", delayMs: 50)
        }
    }

    func resetSwarmResumeLimits() {
        swarmAutoResume.resetLimits()
    }

    func snapshotUI() -> WatcherUISnapshot {
        uiLock.lock()
        defer { uiLock.unlock() }
        return uiSnapshot
    }

    var quarantinedCount: Int {
        return snapshotUI().quarantinedCount
    }

    /// 菜单栏手动点击「展开侧边栏」
    func expandSidebarManually() {
        scanQueue.async { [weak self] in
            guard let self = self else { return }
            self.uiLock.lock()
            let toggleBtn = self.lastSidebarToggleButton
            self.uiLock.unlock()
            if let btn = toggleBtn {
                let err = AXUIElementPerformAction(btn, kAXPressAction as CFString)
                Logger.log("SIDEBAR", "用户触发展开侧边栏 -> AXError=\(err.rawValue)")
                self.sidebarAutoExpandAttempts = 0
                DispatchQueue.main.async { [weak self] in
                    self?.scheduleScan(reason: "manual_expand_sidebar", delayMs: 450)
                }
            }
        }
    }

    /// 菜单栏点击「需要你确认的操作」：切换到对应对话并可靠地把目标应用窗口拉到最前台
    func focusConversation(conversationId: String?, conversationTitle: String? = nil) {
        scanQueue.async { [weak self] in
            guard let self = self else { return }

            // 1. 先取消最小化并把目标应用主窗口置顶（AXRaise）
            let windows = AXHelper.elementsAttr(self.appElement, kAXWindowsAttribute)
            if let win = windows.first {
                if AXHelper.boolAttr(win, kAXMinimizedAttribute) == true {
                    _ = AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }
                _ = AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
                _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
            }

            // 2. 定位并点击目标侧边栏对话（优先用缓存，失败或无 ID 时实时查找侧边栏并按标题匹配）
            let winTitleProvider: () -> [String] = {
                AXHelper.elementsAttr(self.appElement, kAXWindowsAttribute).map { AXHelper.normalizeText(AXHelper.title($0)) }
            }
            var switched = false
            if let cid = conversationId, !cid.isEmpty {
                self.uiLock.lock()
                let btn = self.lastSidebarElements[cid]
                self.uiLock.unlock()
                if let btn = btn {
                    let err = AXHelper.activateSidebarItem(btn, expectedTitle: conversationTitle, windowTitlesProvider: winTitleProvider)
                    if err == .success { switched = true }
                }
            }
            if !switched {
                let targetTitle = (conversationTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if let liveBtn = self.findLiveSidebarConversationButton(targetId: conversationId, targetTitleLower: targetTitle) {
                    let err = AXHelper.activateSidebarItem(liveBtn, expectedTitle: conversationTitle, windowTitlesProvider: winTitleProvider)
                    if err == .success { switched = true }
                }
            }
            Logger.log("FOCUS", "跳转至对话 (id=\(conversationId ?? "nil"), title=\"\(conversationTitle ?? "")\", switched=\(switched)) 并切到前台")

            // 3. 在主线程用现代非废弃的 NSWorkspace.openApplication 强制将目标 App 拉到前台（解决 macOS 14+ 菜单栏 App 调用 app.activate() 被静默忽略的问题）
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if let bundleURL = self.app.bundleURL {
                    let openCfg = NSWorkspace.OpenConfiguration()
                    openCfg.activates = true
                    openCfg.hidesOthers = false
                    NSWorkspace.shared.openApplication(at: bundleURL, configuration: openCfg) { _, err in
                        if err != nil {
                            DispatchQueue.main.async {
                                self.app.unhide()
                                self.app.activate()
                            }
                        }
                    }
                } else {
                    self.app.unhide()
                    self.app.activate()
                }
            }
        }
    }

    /// 实时在侧边栏 AXOutline 中按 ID 或标题查找会话按钮（防缓存元素句柄失效或首轮未捕获 ID）
    private func findLiveSidebarConversationButton(targetId: String?, targetTitleLower: String) -> AXUIElement? {
        let windows = AXHelper.elementsAttr(appElement, kAXWindowsAttribute)
        guard !windows.isEmpty else { return nil }
        var visited = Set<AXElementBox>()
        var nodeCount = 0
        let maxNodes = 2500

        func search(_ elem: AXUIElement, depth: Int) -> AXUIElement? {
            guard depth <= 30, nodeCount < maxNodes else { return nil }
            let box = AXElementBox(element: elem)
            guard !visited.contains(box) else { return nil }
            visited.insert(box)
            nodeCount += 1

            let snap = AXHelper.fastWatchSnapshot(elem)
            if DIRECT_BUTTON_ROLES.contains(snap.role) && snap.identifier.hasPrefix("sidebar.conversation.") {
                if let tid = targetId, !tid.isEmpty, snap.identifier == tid {
                    return elem
                }
                if !targetTitleLower.isEmpty,
                   let parsed = AXHelper.parseSidebarConversation(identifier: snap.identifier, description: snap.desc, title: snap.title) {
                    let pLow = parsed.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if pLow == targetTitleLower || pLow.contains(targetTitleLower) || targetTitleLower.contains(pLow) {
                        return elem
                    }
                }
                return nil
            }
            if PRUNE_ROLES_IN_WATCH_MODE.contains(snap.role) { return nil }
            // 跳过主聊天区的 AXScrollArea（不含 AXOutline），避免把节点预算耗在聊天记录上
            if snap.role == "AXScrollArea" {
                let hasOutline = snap.children.contains { AXHelper.role($0) == "AXOutline" }
                if !hasOutline { return nil }
            }
            let kids = (snap.role == "AXOutline")
                ? Array(snap.children.prefix(100))
                : ((snap.role == "AXSplitGroup") ? snap.children : Array(snap.children.reversed()))
            for c in kids {
                if let found = search(c, depth: depth + 1) { return found }
                if nodeCount >= maxNodes { break }
            }
            return nil
        }

        for w in windows {
            if let found = search(w, depth: 0) { return found }
        }
        return nil
    }

    private func updateUISnapshot(
        currentOpenId: String??,
        currentOpenTitle: String?,
        titleById: [String: String]?,
        sidebarCollapsed: Bool?
    ) {
        let qCount = quarantinedConversations.count
        uiLock.lock()
        if let cid = currentOpenId { uiSnapshot.currentOpenId = cid }
        if let t = currentOpenTitle { uiSnapshot.currentOpenTitle = t }
        if let map = titleById {
            for (k, v) in map { uiSnapshot.titleById[k] = v }
        }
        if let sc = sidebarCollapsed { uiSnapshot.sidebarCollapsed = sc }
        uiSnapshot.quarantinedCount = qCount
        uiLock.unlock()
    }

    func start() -> Bool {
        if SafetyGuard.isForbiddenProcess(app) {
            Logger.log("BLOCKED", "目标进程 \(app.localizedName ?? "") 命中系统安全黑名单，拒绝监听与点击。")
            return false
        }

        let axRes = AXHelper.enableManualAccessibility(pid: pid, enableEnhancedUI: config.enableEnhancedUI)
        Logger.log("ATTACH", "挂载目标进程: \(app.localizedName ?? config.appName) (PID=\(pid)) | policy=\(config.policy.mode) | AXManualAccessibility=\(axRes.manual.rawValue)")

        var obs: AXObserver?
        let createErr = AXObserverCreate(pid, axObserverCallback, &obs)
        guard createErr == .success, let observer = obs else {
            Logger.log("ERROR", "创建 AXObserver 失败 (PID=\(pid), AXError=\(createErr.rawValue))")
            return false
        }
        self.observer = observer

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var registeredCount = 0
        for notif in appNotifications {
            let err = AXObserverAddNotification(observer, appElement, notif as CFString, refcon)
            if err == .success || err == .notificationAlreadyRegistered {
                registeredCount += 1
            }
        }
        attachedElements.insert(AXElementBox(element: appElement))

        CFRunLoopAddSource(
            CFRunLoopGetMain(),
            AXObserverGetRunLoopSource(observer),
            .defaultMode
        )
        Logger.log("WATCH", "AXObserver 已就绪（注册 \(registeredCount) 类通知 | 拟人延迟 \(config.humanDelayMinMs)-\(config.humanDelayMaxMs)ms | 切红旗=\(config.autoSwitchFlaggedConversations) | 兜底轮询 \(config.fallbackPollMs)ms | 限流 \(config.policy.maxClicksPerMinute)/min | dryRun=\(config.dryRun)）")

        scheduleScan(reason: "initial_attach", delayMs: max(config.eventCoalesceMs, 350))

        if config.fallbackPollMs > 0 {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(
                deadline: .now() + .milliseconds(config.fallbackPollMs),
                repeating: .milliseconds(config.fallbackPollMs),
                leeway: .milliseconds(200)
            )
            timer.setEventHandler { [weak self] in
                self?.scheduleScan(reason: "fallback_poll", delayMs: 0)
            }
            timer.resume()
            self.fallbackTimer = timer
        }

        return true
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        pendingScanWorkItem?.cancel()
        pendingScanWorkItem = nil
        fallbackTimer?.cancel()
        fallbackTimer = nil

        if let observer = observer {
            for notif in appNotifications {
                _ = AXObserverRemoveNotification(observer, appElement, notif as CFString)
            }
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(observer),
                .defaultMode
            )
            self.observer = nil
        }
        attachedElements.removeAll()
        // 保持 self 存活直至当前已在 scanQueue 排队或执行中的扫描块安全退出，消除 passUnretained 悬垂指针风险
        scanQueue.async {
            self.pendingDelayedClicks.removeAll()
            self.answeredElicitationQuestions.removeAll()
        }
        Logger.log("DETACH", "已卸载监听进程 PID=\(pid) (\(app.localizedName ?? config.appName))")
    }

    func handleNotification(_ notification: String, element: AXUIElement) {
        guard !isStopped else { return }

        if notification == (kAXUIElementDestroyedNotification as String) {
            attachedElements.remove(AXElementBox(element: element))
            return
        }

        if notification == (kAXWindowCreatedNotification as String) ||
           notification == (kAXSheetCreatedNotification as String) {
            attachExtraObservers(to: element)
        }

        scheduleScan(reason: notification, delayMs: config.eventCoalesceMs)
    }

    private func attachExtraObservers(to element: AXUIElement) {
        guard !isStopped, let observer = observer else { return }
        let box = AXElementBox(element: element)
        guard !attachedElements.contains(box) else { return }

        if attachedElements.count > 120 {
            attachedElements = attachedElements.filter {
                CFEqual($0.element, appElement) || !AXHelper.role($0.element).isEmpty
            }
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let extraNotifs = [
            kAXSheetCreatedNotification as String,
            kAXUIElementDestroyedNotification as String,
            "AXLiveRegionChanged"
        ]
        var ok = false
        for notif in extraNotifs {
            let err = AXObserverAddNotification(observer, element, notif as CFString, refcon)
            if err == .success || err == .notificationAlreadyRegistered {
                ok = true
            }
        }
        if ok {
            attachedElements.insert(box)
        }
    }

    private func scheduleScan(reason: String, delayMs: Int) {
        guard !isStopped else { return }
        pendingScanWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.triggerBackgroundScan(reason: reason)
        }
        pendingScanWorkItem = item
        if delayMs <= 0 {
            DispatchQueue.main.async(execute: item)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: item)
        }
    }

    private func hasBridgeWaiter() -> Bool {
        scanStateLock.lock()
        defer { scanStateLock.unlock() }
        return bridgeWaitersCount > 0
    }

    private func triggerBackgroundScan(reason: String) {
        // 真正的单飞合并：在进入串行 scanQueue 之前加锁去重，彻底消灭高频 AXObserver/fallbackTimer 导致的 FIFO 队列积压与 scan_queue_timeout
        scanStateLock.lock()
        if scanScheduledOrRunning || bridgeWaitersCount > 0 {
            pendingRescanReason = reason
            scanStateLock.unlock()
            return
        }
        scanScheduledOrRunning = true
        scanStateLock.unlock()

        scanQueue.async { [weak self] in
            guard let self = self else { return }
            defer {
                var nextReason: String? = nil
                self.scanStateLock.lock()
                self.scanScheduledOrRunning = false
                if self.bridgeWaitersCount == 0, let r = self.pendingRescanReason {
                    self.pendingRescanReason = nil
                    nextReason = r
                }
                self.scanStateLock.unlock()

                if let r = nextReason, !self.isStopped, !self.app.isTerminated {
                    DispatchQueue.main.async { [weak self] in
                        self?.scheduleScan(reason: r, delayMs: self?.config.eventCoalesceMs ?? 200)
                    }
                }
            }
            guard !self.isStopped, !self.app.isTerminated else { return }
            self.performScan(reason: reason)
        }
    }

    private func performScan(reason: String) {
        let elapsedSinceClickMs = Int(Date().timeIntervalSince(lastGlobalClickTime) * 1000)
        if elapsedSinceClickMs < config.debounceMs {
            let remain = config.debounceMs - elapsedSinceClickMs + 20
            DispatchQueue.main.async { [weak self] in
                self?.scheduleScan(reason: "post_debounce", delayMs: remain)
            }
            return
        }

        pruneCooldownMaps()
        let scanStart = Date()
        let chatWallLimit: TimeInterval = 2.8
        let sidebarWallLimit: TimeInterval = 1.8

        var candidateWindows: [AXUIElement] = []
        var seenWin = Set<AXElementBox>()
        func addWindow(_ w: AXUIElement?) {
            guard let w = w else { return }
            let box = AXElementBox(element: w)
            if !seenWin.contains(box) {
                seenWin.insert(box)
                candidateWindows.append(w)
            }
        }
        addWindow(AXHelper.elementAttr(appElement, kAXFocusedWindowAttribute))
        addWindow(AXHelper.elementAttr(appElement, kAXMainWindowAttribute))
        for w in AXHelper.elementsAttr(appElement, kAXWindowsAttribute) {
            addWindow(w)
        }

        guard !candidateWindows.isEmpty else { return }

        let windowTitles: [String] = candidateWindows.map { AXHelper.normalizeText(AXHelper.title($0)) }
        let primaryWindowTitle = windowTitles.first ?? ""
        let primaryWindowFrame = candidateWindows.first.flatMap { AXHelper.frame($0) }
        let targetTitleSet = Set(config.buttonTitles.map {
        SecurityPolicy.normalizeQuotes($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    })
        let forceTailScroll = (activeSwitchedConversation != nil && (activeSwitchedConversation?.scansAfterSwitch ?? 0) >= 1)

        var visited = Set<AXElementBox>()
        var handledCandidates = Set<AXElementBox>()
        var handledElicitationCards = Set<AXElementBox>()
        var allSidebarEntries: [(info: SidebarConversationInfo, element: AXUIElement)] = []
        var seenSidebarIds = Set<String>()
        var selectedSidebarRows = Set<AXElementBox>()
        var foundSidebarOutline = false
        var sidebarToggleBtn: AXUIElement? = nil
        var mainChatScrollArea: AXUIElement? = nil
        var openWindowErrorText: String? = nil

        var nodeCount = 0
        var chatNodeCount = 0
        var sidebarNodeCount = 0
        var chatStartTime: Date? = nil
        var sidebarStartTime: Date? = nil
        var matchedCount = 0
        var actedInThisPass = false
        var waitingDelayInThisPass = false
        var coolingDownInThisPass = false
        var blockedInThisPass = false
        var hitChatBudget = false
        var hitSidebarBudget = false
        var yieldedForBridge = false

        // 检查当前打开窗口对应的会话是否被用户在菜单栏取消勾选（排除免打扰；侧边栏扫到选中行后还会实时更新）
        var currentWindowExcluded = isAnyWindowTitleExcluded(windowTitles)

        func dfs(_ element: AXUIElement, depth: Int, insideSidebar: Bool, insideSelectedRow: Bool) {
            if self.hasBridgeWaiter() {
                yieldedForBridge = true
                return
            }
            guard !actedInThisPass, !isStopped, !yieldedForBridge, depth <= config.maxDepth, nodeCount < config.maxNodes else {
                if nodeCount >= config.maxNodes {
                    if insideSidebar { hitSidebarBudget = true } else { hitChatBudget = true }
                }
                return
            }
            if insideSidebar {
                guard !hitSidebarBudget, !waitingDelayInThisPass, !coolingDownInThisPass else { return }
                if sidebarStartTime == nil { sidebarStartTime = Date() }
                sidebarNodeCount += 1
                if sidebarNodeCount % 24 == 0 && Date().timeIntervalSince(sidebarStartTime!) > sidebarWallLimit {
                    hitSidebarBudget = true
                    return
                }
            } else {
                guard !hitChatBudget else { return }
                if chatStartTime == nil { chatStartTime = Date() }
                chatNodeCount += 1
                if chatNodeCount % 40 == 0 && Date().timeIntervalSince(chatStartTime!) > chatWallLimit {
                    hitChatBudget = true
                    return
                }
            }
            let box = AXElementBox(element: element)
            guard !visited.contains(box) else { return }
            visited.insert(box)
            nodeCount += 1

            let snap = insideSidebar ? AXHelper.fastSidebarSnapshot(element) : AXHelper.fastWatchSnapshot(element)
            let r = snap.role
            let nowInSidebar = insideSidebar || (r == "AXOutline")

            if r == "AXOutline" {
                // 若主聊天区已命中待放行按钮（拟人延迟或刚点击冷却期），跳过侧边栏遍历，避免高负载下拖慢点击/确认
                if waitingDelayInThisPass || coolingDownInThisPass { return }
                foundSidebarOutline = true
                for selRow in AXHelper.elementsAttr(element, kAXSelectedRowsAttribute) {
                    selectedSidebarRows.insert(AXElementBox(element: selRow))
                }
            }
            let nowSelectedRow: Bool = {
                if insideSelectedRow { return true }
                if nowInSidebar && r == "AXRow" {
                    if selectedSidebarRows.contains(box) { return true }
                    // 仅当 AXOutline 未返回 AXSelectedRows 时才回退逐行查询 AXSelected，避免多出 30+ 次 IPC
                    if selectedSidebarRows.isEmpty && AXHelper.boolAttr(element, kAXSelectedAttribute) == true { return true }
                }
                return false
            }()

            if r == "AXScrollArea" && !nowInSidebar && mainChatScrollArea == nil {
                // 记录主聊天滚动区（排除左侧边栏），用于切到红旗会话后按需滚到底部
                let hasOutlineChild = snap.children.contains { AXHelper.role($0) == "AXOutline" }
                if !hasOutlineChild {
                    mainChatScrollArea = element
                }
            }
            if r == "AXWebArea" {
                DispatchQueue.main.async { [weak self] in
                    self?.attachExtraObservers(to: element)
                }
            }

            // 路径 1：标准按钮角色 —— 识别侧边栏会话 / 侧边栏展开按钮 / 审批按钮
            if DIRECT_BUTTON_ROLES.contains(r) {
                guard snap.enabled else { return }

                // 记录 Gemini 侧边栏折叠/展开按钮（支持中英文全部官方无障碍标签）
                if AXHelper.isSidebarToggleButton(identifier: snap.identifier, description: snap.desc, title: snap.title) {
                    sidebarToggleBtn = element
                    return
                }

                // 收集侧边栏会话列表（用于红旗切换、自动切回原会话、菜单栏勾选管理与错误感知）
                if let parsed = AXHelper.parseSidebarConversation(
                    identifier: snap.identifier,
                    description: snap.desc,
                    title: snap.title
                ) {
                    if !seenSidebarIds.contains(snap.identifier) {
                        seenSidebarIds.insert(snap.identifier)
                        let rawDescLow = snap.desc.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let btnMarkedSelected = nowSelectedRow ||
                            rawDescLow.hasPrefix("selected:") ||
                            rawDescLow.hasPrefix("已选中") ||
                            rawDescLow.hasPrefix("已选择")
                        let info = SidebarConversationInfo(
                            id: snap.identifier,
                            title: parsed.title,
                            isFlagged: parsed.isFlagged,
                            isError: parsed.isError,
                            isSelected: btnMarkedSelected,
                            isInProgress: parsed.isInProgress,
                            isReady: parsed.isReady
                        )
                        allSidebarEntries.append((info, element))
                        if btnMarkedSelected && config.isConversationExcluded(id: info.id, title: info.title) {
                            currentWindowExcluded = true
                        }
                    }
                    return
                }

                guard !nowInSidebar, !currentWindowExcluded else { return }

                let resolved = AXHelper.resolvedButtonLabel(element, snap: snap)
                if let hitTitle = AXHelper.matchTargetTitle(resolved.label, in: targetTitleSet) {
                    let candBox = AXElementBox(element: element)
                    if !handledCandidates.contains(candBox) {
                        handledCandidates.insert(candBox)
                        matchedCount += 1
                        let openConvId = findOpenConversationId(in: allSidebarEntries, windowTitles: windowTitles)
                        switch tryHandleMatchedButton(
                            element,
                            matchedTitle: hitTitle,
                            labelSource: "\(resolved.source):\"\(resolved.label)\"",
                            reason: reason,
                            currentConvId: openConvId,
                            windowFrame: primaryWindowFrame
                        ) {
                        case .acted:
                            actedInThisPass = true
                            return
                        case .waitingDelay:
                            waitingDelayInThisPass = true
                        case .coolingDown:
                            coolingDownInThisPass = true
                        case .blocked:
                            blockedInThisPass = true
                        case .skipped:
                            break
                        }
                    }
                } else if config.autoSelectFirstQuestionOption &&
                          AXHelper.isElicitationCardTriggerControl(label: resolved.label, help: AXHelper.help(element)),
                          let cardElem = AXHelper.findElicitationCardAncestor(from: element) {
                    let cardBox = AXElementBox(element: cardElem)
                    if !handledElicitationCards.contains(cardBox),
                       let qCard = AXHelper.inspectElicitationCard(cardElem, requireSignature: true) {
                        handledElicitationCards.insert(cardBox)
                        matchedCount += 1
                        let openConvId = findOpenConversationId(in: allSidebarEntries, windowTitles: windowTitles)
                        switch tryHandleElicitationCard(
                            qCard,
                            windowTitle: primaryWindowTitle,
                            reason: reason,
                            currentConvId: openConvId
                        ) {
                        case .acted:
                            actedInThisPass = true
                            return
                        case .waitingDelay:
                            waitingDelayInThisPass = true
                        case .coolingDown:
                            coolingDownInThisPass = true
                        case .blocked:
                            blockedInThisPass = true
                        case .skipped:
                            break
                        }
                    }
                }
                return
            }

            // 路径 2：SwiftUI 自定义按钮反查 + 当前聊天区报错横幅检测（中英文官方模板）
            if r == "AXStaticText" && !nowInSidebar {
                let txt = AXHelper.normalizeText(!snap.value.isEmpty ? snap.value : (!snap.title.isEmpty ? snap.title : snap.desc))
                if openWindowErrorText == nil && AXHelper.isChatErrorBanner(txt) {
                    openWindowErrorText = txt
                }

                if !currentWindowExcluded,
                   let hitTitle = AXHelper.matchTargetTitle(txt, in: targetTitleSet),
                   let target = AXHelper.resolveClickableAncestor(from: element),
                   AXHelper.isEnabled(target.element) {
                    let candBox = AXElementBox(element: target.element)
                    if !handledCandidates.contains(candBox) {
                        handledCandidates.insert(candBox)
                        matchedCount += 1
                        let openConvId = findOpenConversationId(in: allSidebarEntries, windowTitles: windowTitles)
                        switch tryHandleMatchedButton(
                            target.element,
                            matchedTitle: hitTitle,
                            labelSource: "viaText:\(target.role)",
                            reason: reason,
                            currentConvId: openConvId,
                            windowFrame: primaryWindowFrame
                        ) {
                        case .acted:
                            actedInThisPass = true
                            return
                        case .waitingDelay:
                            waitingDelayInThisPass = true
                        case .coolingDown:
                            coolingDownInThisPass = true
                        case .blocked:
                            blockedInThisPass = true
                        case .skipped:
                            break
                        }
                    }
                }
                return
            }

            // 路径 3：Gemini 澄清提问多选卡片（ElicitationCardView）自动选第 1 项 + 普通 AXGroup 支持 AXPress
            if r == "AXGroup" && !nowInSidebar && !currentWindowExcluded {
                if config.autoSelectFirstQuestionOption &&
                   AXHelper.isElicitationCardContainerLabel(desc: snap.desc, title: snap.title) {
                    let cardBox = AXElementBox(element: element)
                    if !handledElicitationCards.contains(cardBox),
                       let qCard = AXHelper.inspectElicitationCard(element, requireSignature: false) {
                        handledElicitationCards.insert(cardBox)
                        matchedCount += 1
                        let openConvId = findOpenConversationId(in: allSidebarEntries, windowTitles: windowTitles)
                        switch tryHandleElicitationCard(
                            qCard,
                            windowTitle: primaryWindowTitle,
                            reason: reason,
                            currentConvId: openConvId
                        ) {
                        case .acted:
                            actedInThisPass = true
                            return
                        case .waitingDelay:
                            waitingDelayInThisPass = true
                        case .coolingDown:
                            coolingDownInThisPass = true
                        case .blocked:
                            blockedInThisPass = true
                        case .skipped:
                            break
                        }
                        return
                    }
                }
            }

            if r == "AXGroup" && snap.enabled && !nowInSidebar && !currentWindowExcluded {
                let lbl = AXHelper.normalizeText(!snap.title.isEmpty ? snap.title : snap.desc)
                if let hitTitle = AXHelper.matchTargetTitle(lbl, in: targetTitleSet),
                   snap.children.count <= 8,
                   AXHelper.actionNames(element).contains(kAXPressAction as String) {
                    let candBox = AXElementBox(element: element)
                    if !handledCandidates.contains(candBox) {
                        handledCandidates.insert(candBox)
                        matchedCount += 1
                        let openConvId = findOpenConversationId(in: allSidebarEntries, windowTitles: windowTitles)
                        switch tryHandleMatchedButton(
                            element,
                            matchedTitle: hitTitle,
                            labelSource: "AXGroup:AXPress",
                            reason: reason,
                            currentConvId: openConvId,
                            windowFrame: primaryWindowFrame
                        ) {
                        case .acted:
                            actedInThisPass = true
                            return
                        case .waitingDelay:
                            waitingDelayInThisPass = true
                        case .coolingDown:
                            coolingDownInThisPass = true
                        case .blocked:
                            blockedInThisPass = true
                        case .skipped:
                            break
                        }
                    }
                }
            }

            if PRUNE_ROLES_IN_WATCH_MODE.contains(r) {
                return
            }

            guard depth < config.maxDepth else { return }
            let kids = AXHelper.prioritizedChildren(from: snap, forceFullTailForScroll: forceTailScroll && !nowInSidebar)
            // 侧边栏扫描前 48 行（含顶部导航/笔记本约 10 行 + 最近 38 个固定/活跃会话），兼顾覆盖深度与 Supervisor 内存直读延迟
            let effectiveKids = (r == "AXOutline" && kids.count > 48) ? Array(kids.prefix(48)) : kids
            for child in effectiveKids {
                dfs(child, depth: depth + 1, insideSidebar: nowInSidebar, insideSelectedRow: nowSelectedRow)
                if actedInThisPass || isStopped || yieldedForBridge { break }
                if nowInSidebar && (hitSidebarBudget || waitingDelayInThisPass || coolingDownInThisPass) { break }
                if !nowInSidebar && hitChatBudget { break }
            }
        }

        for win in candidateWindows {
            dfs(win, depth: 0, insideSidebar: false, insideSelectedRow: false)
            if actedInThisPass || hitChatBudget || isStopped || yieldedForBridge { break }
        }
        let hitBudgetLimit = hitChatBudget || hitSidebarBudget

        // 缓存当前打开会话、红旗/侧边栏元素句柄与轻量快照（不向菜单栏倾倒全量历史会话）
        let openConvIdNow = findOpenConversationId(in: allSidebarEntries, windowTitles: windowTitles)
        let selectedConvTitle = allSidebarEntries.first(where: { $0.info.isSelected })?.info.title
        let openConvTitleNow = selectedConvTitle ?? stripGeminiPrefix(primaryWindowTitle)
        var elemMap: [String: AXUIElement] = [:]
        var titleMap: [String: String] = [:]
        for entry in allSidebarEntries {
            elemMap[entry.info.id] = entry.element
            titleMap[entry.info.id] = entry.info.title
        }
        let sidebarScanComplete = foundSidebarOutline && !hitSidebarBudget && !actedInThisPass && !waitingDelayInThisPass && !coolingDownInThisPass && !isStopped && !yieldedForBridge
        uiLock.lock()
        if sidebarScanComplete && !elemMap.isEmpty {
            lastSidebarElements = elemMap
        } else if !elemMap.isEmpty {
            for (k, v) in elemMap { lastSidebarElements[k] = v }
        }
        if !allSidebarEntries.isEmpty {
            let freshInfos = allSidebarEntries.map { $0.info }
            if sidebarScanComplete {
                cachedSidebarEntries = freshInfos
                cachedSidebarIsPartial = false
            } else if cachedSidebarEntries.isEmpty {
                cachedSidebarEntries = freshInfos
                cachedSidebarIsPartial = true
            } else {
                // 提前中断扫描（命中审批按钮/冷却/预算）时，仅增量更新已扫到的条目，绝不用残缺列表覆盖完整缓存
                let freshById = Dictionary(freshInfos.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
                let existingIds = Set(cachedSidebarEntries.map { $0.id })
                let newOnes = freshInfos.filter { !existingIds.contains($0.id) }
                let updatedExisting = cachedSidebarEntries.map { freshById[$0.id] ?? $0 }
                cachedSidebarEntries = Array((newOnes + updatedExisting).prefix(60))
            }
            cachedSidebarUpdatedAt = Date()
            if let oid = openConvIdNow, !oid.isEmpty { cachedOpenId = oid }
            if !openConvTitleNow.isEmpty { cachedOpenTitle = openConvTitleNow }
        }
        if let tb = sidebarToggleBtn { lastSidebarToggleButton = tb }
        uiLock.unlock()

        if yieldedForBridge {
            // 立即让出 scanQueue 给等待中的 AX Bridge 请求，并将本次扫描记为待补扫
            scanStateLock.lock()
            if pendingRescanReason == nil { pendingRescanReason = "post_bridge_yield" }
            scanStateLock.unlock()
            return
        }

        // 侧边栏收起检测 + 礼貌自动展开（不与人工手动收起打架）
        let isSidebarCollapsed = (!hitBudgetLimit && !actedInThisPass && !waitingDelayInThisPass && !coolingDownInThisPass && !foundSidebarOutline)
        if foundSidebarOutline {
            previouslyHadSidebar = true
            sidebarAutoExpandAttempts = 0
        } else if isSidebarCollapsed && config.autoSwitchFlaggedConversations && config.autoExpandCollapsedSidebar,
                  let toggleBtn = sidebarToggleBtn {
            let now = Date()
            let userIdleSec = AXHelper.secondsSinceLastUserInput()
            let kbActive = AXHelper.isKeyboardActive(graceSeconds: keyboardGuardSeconds())
            let cooldownOk = now.timeIntervalSince(lastSidebarAutoExpandTime) >= 30.0
            let canExpand = !kbActive && (!previouslyHadSidebar || userIdleSec >= 5.0) && sidebarAutoExpandAttempts < 1 && cooldownOk
            if canExpand {
                lastSidebarAutoExpandTime = now
                sidebarAutoExpandAttempts += 1
                let err = AXUIElementPerformAction(toggleBtn, kAXPressAction as CFString)
                Logger.log("SIDEBAR", "检测到侧边栏已收起，已自动点击 sidebar_toggle 展开 (AXError=\(err.rawValue))")
                DispatchQueue.main.async { [weak self] in
                    self?.scheduleScan(reason: "after_auto_expand_sidebar", delayMs: 500)
                }
            }
        }
        updateUISnapshot(
            currentOpenId: .some(openConvIdNow),
            currentOpenTitle: openConvTitleNow,
            titleById: titleMap.isEmpty ? nil : titleMap,
            sidebarCollapsed: isSidebarCollapsed
        )

        // 筛选出未被排除的红旗会话
        let flaggedEntries = allSidebarEntries.filter {
            $0.info.isFlagged && !config.isConversationExcluded(id: $0.info.id, title: $0.info.title)
        }
        let seenFlaggedIds = Set(flaggedEntries.map { $0.info.id })

        // 首次扫描静默记录既有历史错误会话，避免对几周前的旧报错误告警
        if !hasSeededInitialErrors && foundSidebarOutline {
            for entry in allSidebarEntries where entry.info.isError {
                alertedKeys.insert("err:\(entry.info.id)")
            }
            hasSeededInitialErrors = true
        } else if foundSidebarOutline {
            // 检测新出现的报错会话（只告警不盲点重试）
            for entry in allSidebarEntries where entry.info.isError {
                guard !config.isConversationExcluded(id: entry.info.id, title: entry.info.title) else { continue }
                let errKey = "err:\(entry.info.id)"
                if !alertedKeys.contains(errKey) {
                    alertedKeys.insert(errKey)
                    let item = PendingReviewItem(
                        key: errKey,
                        timestamp: Date(),
                        conversationId: entry.info.id,
                        conversationTitle: entry.info.title,
                        toolName: nil,
                        tier: "ALERT-Error",
                        reason: "会话出现异常报错（仅提醒，不自动重试）",
                        isErrorAlert: true
                    )
                    Logger.log("ALERT", "检测到托管会话异常报错:「\(entry.info.title)」(\(entry.info.id))")
                    onEvent("ALERT", "会话报错: \(entry.info.title)", item)
                }
            }
        }

        // 检测当前打开的托管会话中的报错横幅
        if let errTxt = openWindowErrorText, !currentWindowExcluded {
            let openId = findOpenConversationId(in: allSidebarEntries, windowTitles: windowTitles)
            let errKey = "open_err:\(openId ?? primaryWindowTitle)"
            if !alertedKeys.contains(errKey) {
                alertedKeys.insert(errKey)
                let item = PendingReviewItem(
                    key: errKey,
                    timestamp: Date(),
                    conversationId: openId,
                    conversationTitle: stripGeminiPrefix(primaryWindowTitle),
                    toolName: nil,
                    tier: "ALERT-Error",
                    reason: "当前会话报错: \(errTxt)",
                    isErrorAlert: true
                )
                Logger.log("ALERT", "当前会话出现异常提示: \(errTxt)")
                onEvent("ALERT", "会话报错: \(errTxt)", item)
            }
        }

        // 红旗久卡告警（stale_alert_minutes > 0）
        let now = Date()
        for entry in flaggedEntries {
            if flaggedFirstSeen[entry.info.id] == nil {
                flaggedFirstSeen[entry.info.id] = now
            }
            if config.staleAlertMinutes > 0,
               let firstSeen = flaggedFirstSeen[entry.info.id],
               now.timeIntervalSince(firstSeen) >= Double(config.staleAlertMinutes * 60) {
                let staleKey = "stale:\(entry.info.id)"
                if !alertedKeys.contains(staleKey) {
                    alertedKeys.insert(staleKey)
                    let item = PendingReviewItem(
                        key: staleKey,
                        timestamp: now,
                        conversationId: entry.info.id,
                        conversationTitle: entry.info.title,
                        toolName: nil,
                        tier: "ALERT-Stale",
                        reason: "红旗已持续超过 \(config.staleAlertMinutes) 分钟未完成，请检查是否卡住",
                        isErrorAlert: true
                    )
                    Logger.log("ALERT", "红旗会话「\(entry.info.title)」已等待超过 \(config.staleAlertMinutes) 分钟")
                    onEvent("ALERT", "会话久卡未处理: \(entry.info.title)", item)
                }
            }
        }
        // 清理红旗已消失的记录、隔离表与已完成人工处理的「待确认」条目
        if !hitSidebarBudget && foundSidebarOutline {
            quarantinedConversations = quarantinedConversations.intersection(seenFlaggedIds)
            flaggedFirstSeen = flaggedFirstSeen.filter { seenFlaggedIds.contains($0.key) }
            alertedKeys = alertedKeys.filter { key in
                if key.hasPrefix("stale:") {
                    let cid = String(key.dropFirst("stale:".count))
                    return seenFlaggedIds.contains(cid)
                }
                return true
            }
            if !blockedInThisPass {
                let visibleIds = Set(allSidebarEntries.map { $0.info.id })
                unflaggedStreakByConvId = unflaggedStreakByConvId.filter { visibleIds.contains($0.key) }
                for entry in allSidebarEntries {
                    if entry.info.isFlagged {
                        unflaggedStreakByConvId[entry.info.id] = 0
                    } else {
                        let nextCount = (unflaggedStreakByConvId[entry.info.id] ?? 0) + 1
                        unflaggedStreakByConvId[entry.info.id] = nextCount
                        if nextCount == 2 {
                            onEvent("CLEAR_CONV_REVIEWS", "\(entry.info.id)\t\(entry.info.title)", nil)
                        }
                    }
                }
            }
            updateUISnapshot(currentOpenId: nil, currentOpenTitle: nil, titleById: nil, sidebarCollapsed: nil)
        }

        // 处理刚刚切入的红旗会话状态机（含自动滚到底部兜底 + 自动预约切回原会话）
        if var active = activeSwitchedConversation {
            if actedInThisPass {
                if config.returnToPreviousConversation,
                   let prevId = active.previousId,
                   let prevTitle = active.previousTitle,
                   prevId != active.id {
                    pendingReturnTarget = PendingReturnTarget(
                        id: prevId,
                        title: prevTitle,
                        readyAfter: now.addingTimeInterval(1.2)
                    )
                    DispatchQueue.main.async { [weak self] in
                        self?.scheduleScan(reason: "check_return_previous", delayMs: 1300)
                    }
                }
                activeSwitchedConversation = nil
            } else if waitingDelayInThisPass || coolingDownInThisPass {
                // 正在等待拟人随机延迟或刚点击后的冷却确认期，保持当前红旗会话等待状态不误隔离
            } else if hitChatBudget {
                // 主聊天区本轮因 Gemini 高负载未扫完，不计入失败次数也不提前隔离，稍后复扫
                DispatchQueue.main.async { [weak self] in
                    self?.scheduleScan(reason: "retry_after_chat_budget", delayMs: 600)
                }
            } else if blockedInThisPass {
                quarantinedConversations.insert(active.id)
                Logger.log("QUARANTINE", "红旗会话「\(active.title)」(\(active.id)) 触发安全拦截，已暂缓自动切换直至你处理完红旗消失。")
                activeSwitchedConversation = nil
                updateUISnapshot(currentOpenId: nil, currentOpenTitle: nil, titleById: nil, sidebarCollapsed: nil)
            } else if let curOpen = openConvIdNow, !curOpen.isEmpty, curOpen != active.id {
                // 当前视口已被用户或外部桥接切离目标红旗会话，绝不把别页未找到按钮误判为 active.id 卡死隔离
                activeSwitchedConversation = nil
            } else if active.scansAfterSwitch == 0 && !active.scrolledToBottom {
                // 首轮未见按钮：可能确认卡片滚出视口外，自动将主聊天区滚动到底部后再复扫！
                if let scrollArea = mainChatScrollArea {
                    let scrolled = AXHelper.scrollAreaToBottom(scrollArea)
                    if scrolled {
                        Logger.log("SCROLL", "切入红旗会话「\(active.title)」后首轮未见按钮，已静默滚至底部准备复扫")
                    }
                }
                active.scrolledToBottom = true
                active.scansAfterSwitch = 1
                activeSwitchedConversation = active
                DispatchQueue.main.async { [weak self] in
                    self?.scheduleScan(reason: "after_scroll_bottom", delayMs: 500)
                }
            } else if active.scansAfterSwitch >= 5 && now.timeIntervalSince(active.switchedAt) >= 6.0 {
                quarantinedConversations.insert(active.id)
                Logger.log("QUARANTINE", "切换并滚底扫描「\(active.title)」后仍未发现可自动放行的按钮，已暂缓自动切换直至红旗刷新。")
                activeSwitchedConversation = nil
                updateUISnapshot(currentOpenId: nil, currentOpenTitle: nil, titleById: nil, sidebarCollapsed: nil)
            } else {
                active.scansAfterSwitch += 1
                activeSwitchedConversation = active
            }
        } else if actedInThisPass, let ret = pendingReturnTarget {
            // 连续放行了同一会话的第二张卡片，延后切回原会话的时间窗口
            pendingReturnTarget = PendingReturnTarget(id: ret.id, title: ret.title, readyAfter: now.addingTimeInterval(1.2))
            DispatchQueue.main.async { [weak self] in
                self?.scheduleScan(reason: "extend_return_previous", delayMs: 1300)
            }
        }

        // 当前已打开会话若触发拦截，同步隔离其红旗 ID（避免已隔离的当前会话饿死其余后台红旗会话）
        let openConvAlreadyQuarantined = (openConvIdNow != nil && quarantinedConversations.contains(openConvIdNow!))
        if blockedInThisPass {
            for entry in flaggedEntries where isEntryCurrentlyOpen(entry.info, windowTitles: windowTitles) {
                quarantinedConversations.insert(entry.info.id)
            }
            updateUISnapshot(currentOpenId: nil, currentOpenTitle: nil, titleById: nil, sidebarCollapsed: nil)
        }
        let allowSwitchDespiteCurrentBlocked = !blockedInThisPass || openConvAlreadyQuarantined

        let launcherBusy = SwarmLauncherLock.isActive()

        // 尝试切换至下一个未隔离的后台红旗会话（主聊天区未扫完、刚点击冷却期、正在批量开窗或用户正在操作/滚动/移动鼠标时，严禁切页）
        var attemptedSwitchThisPass = false
        if !launcherBusy && !actedInThisPass && !waitingDelayInThisPass && !coolingDownInThisPass && !hitChatBudget && allowSwitchDespiteCurrentBlocked && activeSwitchedConversation == nil &&
           config.autoSwitchFlaggedConversations && !flaggedEntries.isEmpty {
            attemptedSwitchThisPass = trySwitchToFlaggedConversation(
                flaggedEntries,
                allSidebarEntries: allSidebarEntries,
                windowTitles: windowTitles,
                candidateWindows: candidateWindows
            )
        }

        // 仍有其他待处理且未隔离的后台红旗会话时，保持 pendingReturnTarget 待命、直接顺序清空队列，避免 A -> B -> A -> C -> A 来回弹跳
        let hasOtherSwitchableFlag = config.autoSwitchFlaggedConversations && flaggedEntries.contains { entry in
            let cid = entry.info.id
            if quarantinedConversations.contains(cid) { return false }
            if let failAt = failedSwitchCooldown[cid], now.timeIntervalSince(failAt) < 12.0 { return false }
            return !isEntryCurrentlyOpen(entry.info, windowTitles: windowTitles)
        }

        // 若审批已完成且所有待切红旗均已处理，自动静默切回原本正在看的会话（批量开窗或用户正在操作鼠标/滚动时推迟，绝不抢页面）
        if !actedInThisPass && !waitingDelayInThisPass && !coolingDownInThisPass && !hitChatBudget && !blockedInThisPass &&
           !attemptedSwitchThisPass && !hasOtherSwitchableFlag && activeSwitchedConversation == nil,
           let ret = pendingReturnTarget,
           now >= ret.readyAfter {
            if launcherBusy {
                pendingReturnTarget = PendingReturnTarget(id: ret.id, title: ret.title, readyAfter: now.addingTimeInterval(2.0))
                DispatchQueue.main.async { [weak self] in
                    self?.scheduleScan(reason: "defer_return_launcher_lock", delayMs: 2200)
                }
            } else if isUserActivelyInteracting(with: candidateWindows) {
                // 若用户在 Gemini 中主动点击了界面，取消自动切回，尊重人工浏览；仅移动/滚轮则顺延等待
                let clickIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
                if app.isActive && clickIdle < 2.0 {
                    pendingReturnTarget = nil
                } else {
                    pendingReturnTarget = PendingReturnTarget(id: ret.id, title: ret.title, readyAfter: now.addingTimeInterval(1.5))
                }
            } else {
                pendingReturnTarget = nil
                let alreadyOnReturnTarget = (openConvIdNow == ret.id) || isConversationCurrentlyOpen(convTitle: ret.title, windowTitles: windowTitles)
                if !alreadyOnReturnTarget {
                    let targetBtn = allSidebarEntries.first(where: { $0.info.id == ret.id })?.element
                        ?? findLiveSidebarConversationButton(targetId: ret.id, targetTitleLower: ret.title.lowercased())
                    if let btn = targetBtn {
                        let winTitleProvider: () -> [String] = {
                            candidateWindows.map { AXHelper.normalizeText(AXHelper.title($0)) }
                        }
                        let err = AXHelper.activateSidebarItem(btn, expectedTitle: ret.title, windowTitlesProvider: winTitleProvider)
                        if err == .success {
                            Logger.log("RETURN", "审批已完成，已自动静默切回原会话「\(ret.title)」")
                            onEvent("RETURN", "已切回原会话「\(ret.title)」", nil)
                        }
                    }
                }
            }
        }

        // Swarm 断点续跑巡检：常规轮询仅在空闲且无红旗审批/切换/开窗互斥锁时运行；手动点「立即巡检」时不受 hitChatBudget/blockedInThisPass 阻断
        let manualSwarmRequested = swarmAutoResume.hasForcedScanPending
        let normalIdleForSwarm = !launcherBusy && !actedInThisPass && !waitingDelayInThisPass && !coolingDownInThisPass && !hitChatBudget &&
            !blockedInThisPass && !attemptedSwitchThisPass && !hasOtherSwitchableFlag &&
            activeSwitchedConversation == nil && pendingReturnTarget == nil && foundSidebarOutline
        if normalIdleForSwarm || (!launcherBusy && manualSwarmRequested && !actedInThisPass && !waitingDelayInThisPass) {
            swarmAutoResume.tick(
                config: config,
                app: app,
                allSidebarEntries: allSidebarEntries,
                windowTitles: windowTitles,
                candidateWindows: candidateWindows,
                isUserInteracting: isUserActivelyInteracting(with: candidateWindows),
                currentOpenId: openConvIdNow,
                currentOpenTitle: openConvTitleNow,
                isCancelled: { [weak self] in
                    guard let self = self else { return true }
                    return self.isStopped || self.app.isTerminated
                },
                windowsProvider: { [weak self] in
                    guard let self = self else { return candidateWindows }
                    var wins: [AXUIElement] = []
                    var seen = Set<AXElementBox>()
                    func pushWin(_ w: AXUIElement?) {
                        guard let w = w else { return }
                        let b = AXElementBox(element: w)
                        if !seen.contains(b) {
                            seen.insert(b)
                            wins.append(w)
                        }
                    }
                    pushWin(AXHelper.elementAttr(self.appElement, kAXFocusedWindowAttribute))
                    pushWin(AXHelper.elementAttr(self.appElement, kAXMainWindowAttribute))
                    for w in AXHelper.elementsAttr(self.appElement, kAXWindowsAttribute) {
                        pushWin(w)
                    }
                    return wins.isEmpty ? candidateWindows : wins
                },
                isUserInteractingProvider: { [weak self] wins in
                    guard let self = self else { return true }
                    return self.isUserActivelyInteracting(with: wins)
                },
                findLiveSidebarButton: { [weak self] cid, titleLow in
                    return self?.findLiveSidebarConversationButton(targetId: cid, targetTitleLower: titleLow)
                },
                onEvent: onEvent,
                onScheduleReturn: { [weak self] pid, ptitle in
                    guard let self = self else { return }
                    self.scanQueue.async { [weak self] in
                        guard let self = self, !self.isStopped else { return }
                        self.pendingReturnTarget = PendingReturnTarget(
                            id: pid,
                            title: ptitle,
                            readyAfter: Date().addingTimeInterval(1.2)
                        )
                        DispatchQueue.main.async { [weak self] in
                            self?.scheduleScan(reason: "swarm_return_previous", delayMs: 1300)
                        }
                    }
                }
            )
        }

        if config.verbose {
            let elapsedMs = Int(Date().timeIntervalSince(scanStart) * 1000)
            if matchedCount > 0 || !flaggedEntries.isEmpty || now.timeIntervalSince(lastVerboseScanLogTime) >= 10.0 {
                lastVerboseScanLogTime = now
                Logger.log("SCAN", "reason=\(reason) windows=\(candidateWindows.count) visited=\(nodeCount) matched=\(matchedCount) flagged=\(flaggedEntries.count) sidebar=\(foundSidebarOutline ? "open" : "collapsed") elapsed=\(elapsedMs)ms\(hitBudgetLimit ? " [TRUNCATED]" : "")")
            }
        }
    }

    private func stripGeminiPrefix(_ windowTitle: String) -> String {
        for sep in [" - ", " — "] {
            if let range = windowTitle.range(of: sep) {
                return String(windowTitle[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return windowTitle
    }

    private func isAnyWindowTitleExcluded(_ windowTitles: [String]) -> Bool {
        uiLock.lock()
        let openId = uiSnapshot.currentOpenId
        let titleMap = uiSnapshot.titleById
        uiLock.unlock()

        for wt in windowTitles {
            let clean = stripGeminiPrefix(wt)
            if config.isConversationExcluded(id: openId, title: clean) { return true }
            for (cid, ctitle) in titleMap where isConversationCurrentlyOpen(convTitle: ctitle, windowTitles: [wt]) {
                if config.isConversationExcluded(id: cid, title: ctitle) {
                    return true
                }
            }
        }
        return false
    }

    private func isEntryCurrentlyOpen(_ info: SidebarConversationInfo, windowTitles: [String]) -> Bool {
        if info.isSelected { return true }
        return isConversationCurrentlyOpen(convTitle: info.title, windowTitles: windowTitles)
    }

    private func findOpenConversationId(
        in entries: [(info: SidebarConversationInfo, element: AXUIElement)],
        windowTitles: [String]
    ) -> String? {
        if let selected = entries.first(where: { $0.info.isSelected }) {
            return selected.info.id
        }
        for entry in entries where isConversationCurrentlyOpen(convTitle: entry.info.title, windowTitles: windowTitles) {
            return entry.info.id
        }
        uiLock.lock()
        let cachedMap = uiSnapshot.titleById
        uiLock.unlock()
        for (cid, title) in cachedMap where isConversationCurrentlyOpen(convTitle: title, windowTitles: windowTitles) {
            return cid
        }
        return nil
    }

    private func isConversationCurrentlyOpen(convTitle: String, windowTitles: [String]) -> Bool {
        return AXHelper.windowTitleMatchesConversation(convTitle: convTitle, windowTitles: windowTitles)
    }

    private func keyboardGuardSeconds() -> TimeInterval {
        return max(5.0, Double(max(0, config.idleBeforeSwitchMs)) / 1000.0)
    }

    /// 判断用户当前是否正在操作键盘/语音输入（全局任意 App）、在目标应用输入框起草内容，或与目标应用进行鼠标/触控板交互
    private func isUserActivelyInteracting(with candidateWindows: [AXUIElement]) -> Bool {
        if AXHelper.isKeyboardActive(graceSeconds: keyboardGuardSeconds()) {
            return true
        }
        if app.isActive && AXHelper.hasUnsentComposerDraft(in: candidateWindows) {
            return true
        }
        guard config.idleBeforeSwitchMs > 0 else { return false }
        let isTouchingApp = app.isActive || AXHelper.isCursorOverAnyWindow(candidateWindows)
        guard isTouchingApp else { return false }
        let idleMs = Int(AXHelper.secondsSinceLastUserInput() * 1000.0)
        return idleMs < config.idleBeforeSwitchMs
    }

    @discardableResult
    private func trySwitchToFlaggedConversation(
        _ flaggedEntries: [(info: SidebarConversationInfo, element: AXUIElement)],
        allSidebarEntries: [(info: SidebarConversationInfo, element: AXUIElement)],
        windowTitles: [String],
        candidateWindows: [AXUIElement]
    ) -> Bool {
        let now = Date()
        clickTimestampsLastMinute = clickTimestampsLastMinute.filter { now.timeIntervalSince($0) < 60.0 }
        guard clickTimestampsLastMinute.count < config.policy.maxClicksPerMinute else { return false }

        let sinceSwitchMs = Int(now.timeIntervalSince(lastSidebarSwitchTime) * 1000)
        guard sinceSwitchMs >= config.sidebarSwitchCooldownMs else { return false }

        if isUserActivelyInteracting(with: candidateWindows) {
            return false
        }

        // 记录切换前用户原本正在看的会话（优先保留 pendingReturnTarget；否则用当前真实打开会话）
        var prevId: String? = pendingReturnTarget?.id
        var prevTitle: String? = pendingReturnTarget?.title
        if prevId == nil {
            if let openEntry = allSidebarEntries.first(where: { isEntryCurrentlyOpen($0.info, windowTitles: windowTitles) }) {
                prevId = openEntry.info.id
                prevTitle = openEntry.info.title
            }
        }

        let winTitleProvider: () -> [String] = {
            candidateWindows.map { AXHelper.normalizeText(AXHelper.title($0)) }
        }

        for entry in flaggedEntries {
            let cand = entry.info
            if quarantinedConversations.contains(cand.id) { continue }
            if let failAt = failedSwitchCooldown[cand.id], now.timeIntervalSince(failAt) < 12.0 { continue }
            if isEntryCurrentlyOpen(cand, windowTitles: windowTitles) { continue }

            // 若目标红旗恰好就是原会话，说明我们正在回到原会话，清空自指返回目标避免日志出现「原会话: 自己」
            var effectivePrevId = prevId
            var effectivePrevTitle = prevTitle
            if effectivePrevId == cand.id {
                effectivePrevId = nil
                effectivePrevTitle = nil
                pendingReturnTarget = nil
            }

            var err = AXHelper.activateSidebarItem(
                entry.element,
                expectedTitle: cand.title,
                windowTitlesProvider: winTitleProvider
            )
            // 若旧句柄因侧边栏重排失效，实时重定位一次再切换
            if err != .success,
               let liveBtn = findLiveSidebarConversationButton(targetId: cand.id, targetTitleLower: cand.title.lowercased()) {
                err = AXHelper.activateSidebarItem(
                    liveBtn,
                    expectedTitle: cand.title,
                    windowTitlesProvider: winTitleProvider
                )
            }

            lastSidebarSwitchTime = now
            if err == .success {
                failedSwitchCooldown.removeValue(forKey: cand.id)
                activeSwitchedConversation = ActiveSwitchedConversation(
                    id: cand.id,
                    title: cand.title,
                    previousId: effectivePrevId,
                    previousTitle: effectivePrevTitle,
                    switchedAt: now,
                    scansAfterSwitch: 0,
                    scrolledToBottom: false
                )
                let origDesc = effectivePrevTitle ?? stripGeminiPrefix(windowTitles.first ?? "")
                Logger.log("SWITCH", "检测到后台红旗待批准会话「\(cand.title)」(\(cand.id))，已静默切换准备审查（原会话: \(origDesc.isEmpty ? "未知" : origDesc)）")
                onEvent("SWITCH", "切至红旗会话「\(cand.title)」", nil)
                DispatchQueue.main.async { [weak self] in
                    self?.scheduleScan(reason: "after_flagged_switch", delayMs: 550)
                }
                return true
            } else {
                failedSwitchCooldown[cand.id] = now
                Logger.log("WARN", "静默切换红旗会话「\(cand.title)」失败 (AXError=\(err.rawValue))，已暂退 12s")
                // 返回 true 阻止同轮触发 pendingReturnTarget 反向抢切
                return true
            }
        }
        return false
    }

    private func tryHandleMatchedButton(
        _ button: AXUIElement,
        matchedTitle: String,
        labelSource: String,
        reason: String,
        currentConvId: String?,
        windowFrame: CGRect? = nil
    ) -> MatchOutcome {
        let ctx = AXHelper.extractParentContext(for: button)
        let convTitle = stripGeminiPrefix(ctx.windowTitle)

        // 双重保险：如果通过卡片窗口标题解析出的会话在排除列表内，直接跳过
        if config.isConversationExcluded(id: currentConvId, title: convTitle) {
            return .skipped
        }

        let frameKey: String
        let buttonFrame = AXHelper.frame(button)
        if let f = buttonFrame {
            frameKey = "\(Int(f.origin.x / 20.0)),\(Int(f.origin.y / 20.0))"
        } else {
            frameKey = "noframe"
        }
        let fingerprint = "\(ctx.windowTitle)|\(ctx.toolName ?? "")|\(matchedTitle)|\(frameKey)|\(ctx.displayTextForLog.prefix(120))"

        let now = Date()
        let prevStrike: (count: Int, lastAt: Date)? = {
            guard let rec = consecutiveClicksByFingerprint[fingerprint],
                  now.timeIntervalSince(rec.lastAt) < 45.0 else { return nil }
            return rec
        }()

        // 卡死卡片熔断：同一张卡片连续点击 3 次仍未消失（如 Gemini MCP 挂死或视图无响应），立即隔离避免无限连点与来回切页！
        if let strike = prevStrike, strike.count >= 3 {
            let stuckKey = "stuck:\(fingerprint)"
            if let targetCid = currentConvId ?? activeSwitchedConversation?.id {
                quarantinedConversations.insert(targetCid)
                updateUISnapshot(currentOpenId: nil, currentOpenTitle: nil, titleById: nil, sidebarCollapsed: nil)
            }
            if recentBlockedLogs[stuckKey] == nil || now.timeIntervalSince(recentBlockedLogs[stuckKey]!) >= 300.0 {
                recentBlockedLogs[stuckKey] = now
                let msg = "同一张「\(ctx.toolName ?? matchedTitle)」卡片连续点击 3 次后仍未消失，已暂停自动点击与切页，请人工检查"
                let review = PendingReviewItem(
                    key: "\(currentConvId ?? convTitle)|\(ctx.toolName ?? matchedTitle)|STUCK-Card",
                    timestamp: now,
                    conversationId: currentConvId ?? activeSwitchedConversation?.id,
                    conversationTitle: convTitle.isEmpty ? (activeSwitchedConversation?.title ?? "当前会话") : convTitle,
                    toolName: ctx.toolName,
                    tier: "STUCK-Card",
                    reason: msg,
                    isErrorAlert: true
                )
                Logger.log("QUARANTINE", "\(msg) | 卡片内容: \(ctx.displayTextForLog)")
                onEvent("BLOCKED", "卡片无响应「\(ctx.toolName ?? matchedTitle)」", review)
            }
            return .blocked
        }

        let effectiveCooldownMs = (prevStrike != nil) ? max(config.sameButtonCooldownMs, 4000) : config.sameButtonCooldownMs
        if let lastClick = recentButtonClicks[fingerprint],
           Int(now.timeIntervalSince(lastClick) * 1000) < effectiveCooldownMs {
            // 按钮仍处于刚点击后的冷却观察期：保持停留在当前页等待卡片消失，不提前切走/切回
            return .coolingDown
        }

        clickTimestampsLastMinute = clickTimestampsLastMinute.filter { now.timeIntervalSince($0) < 60.0 }
        let maxPerMin = config.policy.maxClicksPerMinute
        if clickTimestampsLastMinute.count >= maxPerMin {
            let rlKey = "rate_limit"
            if let lastLog = recentBlockedLogs[rlKey], now.timeIntervalSince(lastLog) < 15.0 {
                return .blocked
            }
            recentBlockedLogs[rlKey] = now
            let msg = "已触发速率熔断（60 秒内已自动点击 \(clickTimestampsLastMinute.count)/\(maxPerMin) 次），暂停放行等待人工核查"
            let review = PendingReviewItem(
                key: rlKey,
                timestamp: now,
                conversationId: currentConvId,
                conversationTitle: convTitle.isEmpty ? "当前会话" : convTitle,
                toolName: ctx.toolName,
                tier: "RATE_LIMIT",
                reason: msg,
                isErrorAlert: false
            )
            Logger.log("BLOCKED", "\(msg) | 工具: \(ctx.toolName ?? "unknown")")
            onEvent("RATE_LIMIT", msg, review)
            return .blocked
        }

        let decision = safetyGuard.evaluate(
            app: app,
            button: button,
            matchedTitle: matchedTitle,
            context: ctx
        )

        if !decision.allowed {
            // 禁用按钮、工具栏按钮、轮次导航等非审批控件静默跳过，不报错、不隔离会话、不阻断继续寻找下方的真确认卡片
            if decision.tier == "L2-Disabled" ||
               decision.tier == "L2-NonApprovalUI" ||
               decision.tier == "L2-Toolbar" ||
               AXHelper.role(button).isEmpty {
                return .skipped
            }
            if let lastLog = recentBlockedLogs[fingerprint], now.timeIntervalSince(lastLog) < 300.0 {
                return .blocked
            }
            recentBlockedLogs[fingerprint] = now
            let review = PendingReviewItem(
                key: "\(currentConvId ?? convTitle)|\(ctx.toolName ?? matchedTitle)|\(decision.tier)",
                timestamp: now,
                conversationId: currentConvId ?? activeSwitchedConversation?.id,
                conversationTitle: convTitle.isEmpty ? (activeSwitchedConversation?.title ?? "当前会话") : convTitle,
                toolName: ctx.toolName,
                tier: decision.tier,
                reason: decision.reason,
                isErrorAlert: false
            )
            Logger.log(
                "BLOCKED",
                "[\(decision.tier)] 拦截按钮 \"\(matchedTitle)\" (\(labelSource)) | 原因: \(decision.reason) | 卡片内容: \(ctx.displayTextForLog.isEmpty ? "(空)" : ctx.displayTextForLog)"
            )
            onEvent("BLOCKED", "已拦截「\(ctx.toolName ?? matchedTitle)」", review)
            return .blocked
        }

        // 拟人随机延迟（非阻塞）：首次通过安全预检后记录随机放行时刻，期间不卡扫描队列；若用户提前手动处理或切换对话则自动放弃
        let delayKey = "\(ctx.windowTitle)|\(ctx.toolName ?? "")|\(matchedTitle)|\(ctx.displayTextForLog.prefix(120))"
        let minDelayMs = max(0, config.humanDelayMinMs)
        let maxDelayMs = max(minDelayMs, config.humanDelayMaxMs)
        if maxDelayMs > 0 {
            if let readyAt = pendingDelayedClicks[delayKey] {
                if now < readyAt {
                    return .waitingDelay
                }
                if AXHelper.isKeyboardActive(graceSeconds: keyboardGuardSeconds()) {
                    DispatchQueue.main.async { [weak self] in
                        self?.scheduleScan(reason: "defer_keyboard_active", delayMs: 1200)
                    }
                    return .waitingDelay
                }
                pendingDelayedClicks.removeValue(forKey: delayKey)
            } else {
                let waitMs = (minDelayMs == maxDelayMs) ? minDelayMs : Int.random(in: minDelayMs...maxDelayMs)
                pendingDelayedClicks[delayKey] = now.addingTimeInterval(Double(waitMs) / 1000.0)
                let waitSecStr = String(format: "%.1f", Double(waitMs) / 1000.0)
                Logger.log("DELAY", "[\(decision.tier)] 安全预检通过，拟人延迟 \(waitSecStr)s 后放行「\(ctx.toolName ?? matchedTitle)」")
                onEvent("DELAY", "等待 \(waitSecStr)s 后放行「\(ctx.toolName ?? matchedTitle)」", nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(waitMs + 80)) { [weak self] in
                    self?.scheduleScan(reason: "human_delay_ready", delayMs: 0)
                }
                return .waitingDelay
            }
        }

        if config.dryRun {
            lastGlobalClickTime = now
            recentButtonClicks[fingerprint] = now
            Logger.log(
                "DRY-RUN",
                "[\(decision.tier)] 模拟 AXPress -> \"\(matchedTitle)\" (\(labelSource), trigger=\(reason)) | 卡片内容: \(ctx.displayTextForLog)"
            )
            onEvent("DRY-RUN", "演练放行「\(ctx.toolName ?? matchedTitle)」", nil)
            return .acted
        }

        // 全局键盘护栏：只要用户正按住任意键或 5 秒内有键盘活动，延后自动点击（不抢焦点、不打断输入/语音按键）
        if AXHelper.isKeyboardActive(graceSeconds: keyboardGuardSeconds()) {
            DispatchQueue.main.async { [weak self] in
                self?.scheduleScan(reason: "defer_keyboard_active", delayMs: 1200)
            }
            return .waitingDelay
        }

        // 仅当按钮不在当前窗口可见区域内时才调用 AXScrollToVisible，避免打扰已可见的 SwiftUI 按钮；滚入后留 50ms 稳定布局
        let alreadyVisibleInWindow: Bool = {
            guard let wf = windowFrame, let bf = buttonFrame, bf.width > 1, bf.height > 1 else { return false }
            return wf.insetBy(dx: -4, dy: -4).contains(bf)
        }()
        if !alreadyVisibleInWindow {
            if AXUIElementPerformAction(button, "AXScrollToVisible" as CFString) == .success {
                usleep(50_000)
            }
        }
        let err = AXUIElementPerformAction(button, kAXPressAction as CFString)
        lastGlobalClickTime = now
        recentButtonClicks[fingerprint] = now
        consecutiveClicksByFingerprint[fingerprint] = (count: (prevStrike?.count ?? 0) + 1, lastAt: now)
        clickTimestampsLastMinute.append(now)

        if err == .success {
            Logger.log(
                "PRESSED",
                "[\(decision.tier)] 成功执行 AXPress -> \"\(matchedTitle)\" (\(labelSource), trigger=\(reason)) | 卡片内容: \(ctx.displayTextForLog)"
            )
            if let cid = currentConvId ?? activeSwitchedConversation?.id {
                onEvent("CLEAR_CONV_REVIEWS", "\(cid)\t\(convTitle)", nil)
            } else if !convTitle.isEmpty {
                onEvent("CLEAR_CONV_REVIEWS", "\t\(convTitle)", nil)
            }
            onEvent("PRESSED", "已放行「\(ctx.toolName ?? matchedTitle)」", nil)
            return .acted
        } else {
            Logger.log(
                "WARN",
                "AXPress 失败 -> \"\(matchedTitle)\" (AXError=\(err.rawValue), trigger=\(reason)) | 卡片内容: \(ctx.displayTextForLog)"
            )
            return .skipped
        }
    }

    /// 自动处理 Gemini 澄清提问多选卡片：默认经拟人延迟点击第 1 个选项，多选/末题时自动点击「下一题 / 提交」
    private func tryHandleElicitationCard(
        _ card: AXHelper.ElicitationCardInfo,
        windowTitle: String,
        reason: String,
        currentConvId: String?
    ) -> MatchOutcome {
        let convTitle = stripGeminiPrefix(windowTitle)
        if config.isConversationExcluded(id: currentConvId, title: convTitle) {
            return .skipped
        }

        let now = Date()
        let qKey = "\(windowTitle)|\(card.pageIndicator)|\(card.questionText.prefix(120))"
        let recentlyPickedOption = answeredElicitationQuestions[qKey].map { now.timeIntervalSince($0) < 30.0 } ?? false
        let hasSelection = card.hasAnySelectedOption || recentlyPickedOption

        let targetButton: AXUIElement
        let targetLabel: String
        let actionTag: String
        let isOptionClick: Bool

        if !hasSelection {
            guard let firstOpt = card.options.first else {
                // 纯自由文本输入题（无选项），绝不盲点「跳过」或「关闭」
                return .skipped
            }
            targetButton = firstOpt.element
            targetLabel = firstOpt.label
            actionTag = "首项「\(AXHelper.normalizeText(firstOpt.label, maxLength: 24))」"
            isOptionClick = true
        } else if let sub = card.submitButton {
            targetButton = sub.element
            targetLabel = sub.label
            actionTag = "提交提问回答"
            isOptionClick = false
        } else if let nxt = card.nextButton {
            targetButton = nxt.element
            targetLabel = nxt.label
            actionTag = "下一题"
            isOptionClick = false
        } else {
            return .skipped
        }

        let fingerprint = "elicitation|\(qKey)|\(isOptionClick ? "opt1" : targetLabel)"
        if let lastClick = recentButtonClicks[fingerprint],
           Int(now.timeIntervalSince(lastClick) * 1000) < config.sameButtonCooldownMs {
            return .skipped
        }

        clickTimestampsLastMinute = clickTimestampsLastMinute.filter { now.timeIntervalSince($0) < 60.0 }
        let maxPerMin = config.policy.maxClicksPerMinute
        if clickTimestampsLastMinute.count >= maxPerMin {
            let rlKey = "rate_limit"
            if let lastLog = recentBlockedLogs[rlKey], now.timeIntervalSince(lastLog) < 15.0 {
                return .blocked
            }
            recentBlockedLogs[rlKey] = now
            let msg = "已触发速率熔断（60 秒内已自动点击 \(clickTimestampsLastMinute.count)/\(maxPerMin) 次），暂停放行等待人工核查"
            let review = PendingReviewItem(
                key: rlKey,
                timestamp: now,
                conversationId: currentConvId,
                conversationTitle: convTitle.isEmpty ? "当前会话" : convTitle,
                toolName: "澄清提问",
                tier: "RATE_LIMIT",
                reason: msg,
                isErrorAlert: false
            )
            Logger.log("BLOCKED", "\(msg) | 澄清提问卡片")
            onEvent("RATE_LIMIT", msg, review)
            return .blocked
        }

        let decision = safetyGuard.evaluateElicitationCard(
            app: app,
            questionText: card.questionText,
            targetLabel: targetLabel,
            hasSecureField: card.hasSecureField
        )
        if !decision.allowed {
            if let lastLog = recentBlockedLogs[fingerprint], now.timeIntervalSince(lastLog) < 300.0 {
                return .blocked
            }
            recentBlockedLogs[fingerprint] = now
            let review = PendingReviewItem(
                key: "\(currentConvId ?? convTitle)|elicitation|\(decision.tier)",
                timestamp: now,
                conversationId: currentConvId ?? activeSwitchedConversation?.id,
                conversationTitle: convTitle.isEmpty ? (activeSwitchedConversation?.title ?? "当前会话") : convTitle,
                toolName: "澄清提问",
                tier: decision.tier,
                reason: decision.reason,
                isErrorAlert: false
            )
            Logger.log("BLOCKED", "[\(decision.tier)] 拦截澄清提问自动选择 | 原因: \(decision.reason) | 问题: \(card.questionText.prefix(160))")
            onEvent("BLOCKED", "已拦截高危提问选项", review)
            return .blocked
        }

        // 拟人随机延迟（非阻塞），与审批卡片共享同一延迟机制
        let delayKey = fingerprint
        let minDelayMs = max(0, config.humanDelayMinMs)
        let maxDelayMs = max(minDelayMs, config.humanDelayMaxMs)
        if maxDelayMs > 0 {
            if let readyAt = pendingDelayedClicks[delayKey] {
                if now < readyAt {
                    return .waitingDelay
                }
                if AXHelper.isKeyboardActive(graceSeconds: keyboardGuardSeconds()) {
                    DispatchQueue.main.async { [weak self] in
                        self?.scheduleScan(reason: "defer_keyboard_active", delayMs: 1200)
                    }
                    return .waitingDelay
                }
                pendingDelayedClicks.removeValue(forKey: delayKey)
            } else {
                let waitMs = (minDelayMs == maxDelayMs) ? minDelayMs : Int.random(in: minDelayMs...maxDelayMs)
                pendingDelayedClicks[delayKey] = now.addingTimeInterval(Double(waitMs) / 1000.0)
                let waitSecStr = String(format: "%.1f", Double(waitMs) / 1000.0)
                Logger.log("DELAY", "[\(decision.tier)] 拟人延迟 \(waitSecStr)s 后选择 \(actionTag) (页码: \(card.pageIndicator.isEmpty ? "单题" : card.pageIndicator))")
                onEvent("DELAY", "等待 \(waitSecStr)s 后选\(actionTag)", nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(waitMs + 80)) { [weak self] in
                    self?.scheduleScan(reason: "human_delay_ready", delayMs: 0)
                }
                return .waitingDelay
            }
        }

        if config.dryRun {
            lastGlobalClickTime = now
            recentButtonClicks[fingerprint] = now
            if isOptionClick { answeredElicitationQuestions[qKey] = now }
            Logger.log("DRY-RUN", "[\(decision.tier)] 模拟点击澄清提问 \(actionTag) (trigger=\(reason)) | 问题: \(card.questionText.prefix(160))")
            onEvent("DRY-RUN", "演练选择\(actionTag)", nil)
            return .acted
        }

        // 全局键盘护栏：有按键按下或 5 秒内有键盘输入时延后点击澄清选项
        if AXHelper.isKeyboardActive(graceSeconds: keyboardGuardSeconds()) {
            DispatchQueue.main.async { [weak self] in
                self?.scheduleScan(reason: "defer_keyboard_active", delayMs: 1200)
            }
            return .waitingDelay
        }

        _ = AXUIElementPerformAction(targetButton, "AXScrollToVisible" as CFString)
        let err = AXUIElementPerformAction(targetButton, kAXPressAction as CFString)
        lastGlobalClickTime = now
        recentButtonClicks[fingerprint] = now
        clickTimestampsLastMinute.append(now)

        if err == .success {
            if isOptionClick {
                answeredElicitationQuestions[qKey] = now
            }
            Logger.log(
                "PRESSED",
                "[\(decision.tier)] 成功点击澄清提问 \(actionTag) (页码=\(card.pageIndicator.isEmpty ? "单题" : card.pageIndicator), trigger=\(reason)) | 问题: \(card.questionText.prefix(160))"
            )
            if let cid = currentConvId ?? activeSwitchedConversation?.id {
                onEvent("CLEAR_CONV_REVIEWS", "\(cid)\t\(convTitle)", nil)
            } else if !convTitle.isEmpty {
                onEvent("CLEAR_CONV_REVIEWS", "\t\(convTitle)", nil)
            }
            onEvent("PRESSED", "已选\(actionTag)", nil)
        } else {
            Logger.log(
                "WARN",
                "澄清提问 AXPress 失败 -> \(actionTag) (AXError=\(err.rawValue), trigger=\(reason))"
            )
        }
        return .acted
    }

    private func pruneCooldownMaps() {
        let now = Date()
        let ttl = max(Double(config.sameButtonCooldownMs) / 1000.0 * 2.0, 10.0)
        recentButtonClicks = recentButtonClicks.filter { now.timeIntervalSince($0.value) < ttl }
        consecutiveClicksByFingerprint = consecutiveClicksByFingerprint.filter { now.timeIntervalSince($0.value.lastAt) < 45.0 }
        failedSwitchCooldown = failedSwitchCooldown.filter { now.timeIntervalSince($0.value) < 15.0 }
        // 与 300s 拦截日志去重窗口对齐（320s），避免每 60s 提前清理导致重复刷屏与提示音
        recentBlockedLogs = recentBlockedLogs.filter { now.timeIntervalSince($0.value) < 320.0 }
        // 清理已过期超过 15s 的拟人延迟记录（用户已手动点完或切换对话的卡片）
        pendingDelayedClicks = pendingDelayedClicks.filter { now.timeIntervalSince($0.value) < 15.0 }
        answeredElicitationQuestions = answeredElicitationQuestions.filter { now.timeIntervalSince($0.value) < 45.0 }
    }

    // MARK: - Local AX Bridge 执行原语（供 swarm-dashboard Supervisor 调用，全部串行于 scanQueue 零竞态）

    private func collectLiveWindows() -> [AXUIElement] {
        var wins: [AXUIElement] = []
        var seen = Set<AXElementBox>()
        func push(_ w: AXUIElement?) {
            guard let w = w else { return }
            let b = AXElementBox(element: w)
            if !seen.contains(b) {
                seen.insert(b)
                wins.append(w)
            }
        }
        push(AXHelper.elementAttr(appElement, kAXFocusedWindowAttribute))
        push(AXHelper.elementAttr(appElement, kAXMainWindowAttribute))
        for w in AXHelper.elementsAttr(appElement, kAXWindowsAttribute) {
            push(w)
        }
        return wins
    }

    private func serializeSidebarEntry(_ info: SidebarConversationInfo) -> [String: Any] {
        return [
            "id": info.id,
            "title": String(info.title.prefix(160)),
            "is_flagged": info.isFlagged,
            "is_error": info.isError,
            "is_selected": info.isSelected,
            "is_in_progress": info.isInProgress,
            "is_ready": info.isReady
        ]
    }

    private func serializeHardFilter(_ hard: SwarmJudgeVerdict?) -> Any {
        guard let h = hard else { return NSNull() }
        return [
            "action": h.action.rawValue,
            "reason": h.reason,
            "source": h.source
        ]
    }

    private func matchBridgeEntry(
        in entries: [DeepSidebarEntry],
        conversationId: String?,
        title: String?
    ) -> DeepSidebarEntry? {
        let cid = (conversationId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !cid.isEmpty, let hit = entries.first(where: { $0.info.id == cid }) {
            return hit
        }
        let cleanTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return nil }
        let titleLow = cleanTitle.lowercased()
        if let exact = entries.first(where: { $0.info.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == titleLow }) {
            return exact
        }
        return entries.first(where: {
            let t = $0.info.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !t.isEmpty && (t.hasPrefix(titleLow) || titleLow.hasPrefix(t))
        })
    }

    private func resolveBridgeTarget(
        in wins: [AXUIElement],
        conversationId: String?,
        title: String?,
        allowScroll: Bool
    ) -> (entry: DeepSidebarEntry, scrollBar: AXUIElement?)? {
        // 快路径 0：直接命中 performScan 实时维护的内存缓存（0 次 AX IPC，毫秒级返回，避免 120+ 历史行遍历超时）
        uiLock.lock()
        let cachedInfos = cachedSidebarEntries
        let cachedElems = lastSidebarElements
        uiLock.unlock()

        if !cachedInfos.isEmpty {
            let cachedDeep: [DeepSidebarEntry] = cachedInfos.compactMap { info in
                guard let elem = cachedElems[info.id] else { return nil }
                return DeepSidebarEntry(info: info, element: elem, scrollPosition: nil)
            }
            if let hit = matchBridgeEntry(in: cachedDeep, conversationId: conversationId, title: title) {
                return (hit, nil)
            }
        }

        // 快速路径 1：仅扫描侧边栏顶部 55 行（不再全扫 120+ 历史行）
        if let containers = SwarmSidebarScanner.findSidebarContainers(in: wins) {
            let topEntries = SwarmSidebarScanner.readOutlineEntries(outline: containers.outline, scrollPosition: nil, maxRows: 55)
            if let hit = matchBridgeEntry(in: topEntries, conversationId: conversationId, title: title) {
                return (hit, containers.scrollBar)
            }
        }

        if allowScroll && !SwarmLauncherLock.isActive() {
            let deep = SwarmSidebarScanner.collectAllEntries(
                in: wins,
                fallbackEntries: [],
                allowScroll: true,
                ensureStartAtTop: false,
                isCancelled: { [weak self] in self?.isStopped ?? true },
                isUserInteracting: { [weak self] in self?.isUserActivelyInteracting(with: wins) ?? true }
            )
            if let hit = matchBridgeEntry(in: deep.entries, conversationId: conversationId, title: title) {
                return (hit, deep.scrollBar)
            }
        }
        return nil
    }

    private final class SendableTimeoutBox: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        func markTimedOut() {
            lock.lock(); flag = true; lock.unlock()
        }
        func isTimedOut() -> Bool {
            lock.lock(); defer { lock.unlock() }; return flag
        }
    }

    private func runOnScanQueueSync(timeoutSec: TimeInterval = 11.0, _ block: @escaping () -> BridgeResponse) -> BridgeResponse {
        if isStopped || app.isTerminated {
            return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "target_app_unavailable"])
        }
        scanStateLock.lock()
        bridgeWaitersCount += 1
        scanStateLock.unlock()

        let timeoutBox = SendableTimeoutBox()
        let sem = DispatchSemaphore(value: 0)
        var result: BridgeResponse? = nil

        scanQueue.async { [weak self] in
            defer {
                if let self = self {
                    var kickReason: String? = nil
                    self.scanStateLock.lock()
                    self.bridgeWaitersCount = max(0, self.bridgeWaitersCount - 1)
                    if self.bridgeWaitersCount == 0 && !self.scanScheduledOrRunning, let r = self.pendingRescanReason {
                        self.pendingRescanReason = nil
                        kickReason = r
                    }
                    self.scanStateLock.unlock()
                    if let r = kickReason, !self.isStopped, !self.app.isTerminated {
                        DispatchQueue.main.async { [weak self] in
                            self?.scheduleScan(reason: r, delayMs: 200)
                        }
                    }
                }
                sem.signal()
            }
            if timeoutBox.isTimedOut() { return }

            guard let self = self, !self.isStopped, !self.app.isTerminated else {
                result = BridgeResponse(statusCode: 503, body: ["ok": false, "error": "target_app_unavailable"])
                return
            }
            result = block()
        }
        if sem.wait(timeout: .now() + timeoutSec) == .timedOut {
            timeoutBox.markTimedOut()
            return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "scan_queue_timeout"])
        }
        return result ?? BridgeResponse(statusCode: 500, body: ["ok": false, "error": "empty_bridge_result"])
    }

    private func scheduleBridgeReturn(prevId: String?, prevTitle: String?, targetId: String, returnToPrevious: Bool) {
        guard returnToPrevious, let pid = prevId, let ptitle = prevTitle, !pid.isEmpty, pid != targetId else { return }
        self.pendingReturnTarget = PendingReturnTarget(
            id: pid,
            title: ptitle,
            readyAfter: Date().addingTimeInterval(1.2)
        )
        DispatchQueue.main.async { [weak self] in
            self?.scheduleScan(reason: "bridge_return_previous", delayMs: 1300)
        }
    }

    func bridgeListSidebar(allowScroll: Bool) -> BridgeResponse {
        // 零阻塞快速路径：默认直读 performScan 每秒刷新的侧边栏内存缓存（<1ms 响应，彻底消灭 scan_queue_timeout 与 72KB 历史倾倒）
        if !allowScroll {
            uiLock.lock()
            let cached = cachedSidebarEntries
            let cachedPartial = cachedSidebarIsPartial
            let updatedAt = cachedSidebarUpdatedAt
            let openIdCached = cachedOpenId
            let openTitleCached = cachedOpenTitle
            uiLock.unlock()

            let cacheAge = Date().timeIntervalSince(updatedAt)
            if !cached.isEmpty && cacheAge <= 12.0 {
                let idleSec = AXHelper.secondsSinceLastUserInput()
                let voiceActive = AXHelper.isVoiceInputActive(graceSeconds: keyboardGuardSeconds())
                let kbActive = voiceActive || AXHelper.isKeyboardActive(graceSeconds: keyboardGuardSeconds())
                let launcherBusy = SwarmLauncherLock.isActive()
                let userInteracting = kbActive || ((config.idleBeforeSwitchMs > 0) && app.isActive && Int(idleSec * 1000.0) < config.idleBeforeSwitchMs)
                return BridgeResponse(statusCode: 200, body: [
                    "ok": true,
                    "cached": true,
                    "sidebar_partial": cachedPartial,
                    "cache_age_ms": Int(cacheAge * 1000.0),
                    "open_conversation_id": openIdCached,
                    "open_conversation_title": String(openTitleCached.prefix(160)),
                    "user_interacting": userInteracting,
                    "keyboard_active": kbActive,
                    "voice_active": voiceActive,
                    "idle_seconds": round(idleSec * 10.0) / 10.0,
                    "launcher_lock_active": launcherBusy,
                    "entries": cached.prefix(50).map { self.serializeSidebarEntry($0) }
                ])
            }
        }

        return runOnScanQueueSync { [weak self] in
            guard let self = self else {
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "watcher_deallocated"])
            }
            let wins = self.collectLiveWindows()
            guard !wins.isEmpty else {
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "no_target_windows"])
            }
            let winTitles = wins.map { AXHelper.normalizeText(AXHelper.title($0)) }
            let userInteracting = self.isUserActivelyInteracting(with: wins)
            let launcherBusy = SwarmLauncherLock.isActive()
            let idleSec = AXHelper.secondsSinceLastUserInput()

            let scanned = SwarmSidebarScanner.collectAllEntries(
                in: wins,
                fallbackEntries: [],
                allowScroll: allowScroll && !launcherBusy && !userInteracting,
                ensureStartAtTop: false,
                isCancelled: { [weak self] in self?.isStopped ?? true },
                isUserInteracting: { [weak self] in self?.isUserActivelyInteracting(with: wins) ?? true }
            )
            let pairs = scanned.entries.map { ($0.info, $0.element) }
            let openId = self.findOpenConversationId(in: pairs, windowTitles: winTitles)
            let openTitle = scanned.entries.first(where: { $0.info.isSelected })?.info.title
                ?? self.stripGeminiPrefix(winTitles.first ?? "")

            let scannedInfos = scanned.entries.map { $0.info }
            if !scannedInfos.isEmpty {
                self.uiLock.lock()
                if scannedInfos.count >= self.cachedSidebarEntries.count || self.cachedSidebarIsPartial {
                    self.cachedSidebarEntries = Array(scannedInfos.prefix(60))
                    self.cachedSidebarIsPartial = false
                    self.cachedSidebarUpdatedAt = Date()
                }
                self.uiLock.unlock()
            }

            let voiceActive = AXHelper.isVoiceInputActive(graceSeconds: self.keyboardGuardSeconds())
            let kbActive = voiceActive || AXHelper.isKeyboardActive(graceSeconds: self.keyboardGuardSeconds())
            return BridgeResponse(statusCode: 200, body: [
                "ok": true,
                "cached": false,
                "sidebar_partial": false,
                "open_conversation_id": openId ?? "",
                "open_conversation_title": String(openTitle.prefix(160)),
                "user_interacting": userInteracting,
                "keyboard_active": kbActive,
                "voice_active": voiceActive,
                "idle_seconds": round(idleSec * 10.0) / 10.0,
                "launcher_lock_active": launcherBusy,
                "entries": scanned.entries.prefix(60).map { self.serializeSidebarEntry($0.info) }
            ])
        }
    }

    func bridgeInspectChat(
        conversationId: String?,
        title: String?,
        force: Bool,
        returnToPrevious: Bool,
        allowScroll: Bool
    ) -> BridgeResponse {
        return runOnScanQueueSync { [weak self] in
            guard let self = self else {
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "watcher_deallocated"])
            }
            if SwarmLauncherLock.isActive() {
                return BridgeResponse(statusCode: 409, body: ["ok": false, "busy": "launcher_lock", "error": "swarm_launcher_active"])
            }
            if !force && self.activeSwitchedConversation != nil {
                return BridgeResponse(statusCode: 409, body: ["ok": false, "busy": "approval_in_progress", "error": "approval_switch_in_progress"])
            }
            let wins = self.collectLiveWindows()
            guard !wins.isEmpty else {
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "no_target_windows"])
            }
            if !force && self.isUserActivelyInteracting(with: wins) {
                return BridgeResponse(statusCode: 409, body: ["ok": false, "busy": "user_interacting", "error": "user_is_interacting"])
            }

            let winTitles = wins.map { AXHelper.normalizeText(AXHelper.title($0)) }
            guard let resolved = self.resolveBridgeTarget(in: wins, conversationId: conversationId, title: title, allowScroll: allowScroll) else {
                return BridgeResponse(statusCode: 404, body: ["ok": false, "error": "conversation_not_found"])
            }
            let entry = resolved.entry
            let uiSnap = self.snapshotUI()
            let prevId = uiSnap.currentOpenId
            let prevTitle = uiSnap.currentOpenTitle

            let alreadyOpen = entry.info.isSelected || AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: winTitles)
            var switched = false
            if !alreadyOpen {
                let ok = SwarmSidebarScanner.activateEntry(
                    entry,
                    scrollBar: resolved.scrollBar,
                    windowsProvider: { [weak self] in self?.collectLiveWindows() ?? wins },
                    findLiveSidebarButton: { [weak self] cid, tlow in
                        self?.findLiveSidebarConversationButton(targetId: cid, targetTitleLower: tlow)
                    }
                )
                guard ok else {
                    return BridgeResponse(statusCode: 409, body: ["ok": false, "error": "switch_failed", "entry": self.serializeSidebarEntry(entry.info)])
                }
                switched = true
                usleep(500_000)
            }

            let liveWins = self.collectLiveWindows()
            let liveTitles = liveWins.map { AXHelper.normalizeText(AXHelper.title($0)) }
            if switched && !AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: liveTitles) {
                self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: returnToPrevious)
                return BridgeResponse(statusCode: 409, body: ["ok": false, "error": "window_title_mismatch", "entry": self.serializeSidebarEntry(entry.info)])
            }

            let chatSnap = SwarmChatInspector.inspectActiveChat(in: liveWins)
            let hard = SwarmResumeJudge.hardPreFilterSnapshot(chatSnap)
            if switched {
                self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: returnToPrevious)
            }

            return BridgeResponse(statusCode: 200, body: [
                "ok": true,
                "switched": switched,
                "entry": self.serializeSidebarEntry(entry.info),
                "is_streaming": chatSnap.isStreaming,
                "composer_draft_empty": chatSnap.composerDraftEmpty,
                "has_composer": chatSnap.composerTextArea != nil,
                "last_user_message": chatSnap.lastUserMessage,
                "last_assistant_reply": chatSnap.lastAssistantReply,
                "error_banner": chatSnap.errorBanner ?? "",
                "hard_filter": self.serializeHardFilter(hard)
            ])
        }
    }

    func bridgeSendReply(
        conversationId: String?,
        title: String?,
        text: String,
        force: Bool,
        returnToPrevious: Bool,
        dryRun: Bool
    ) -> BridgeResponse {
        let guardCheck = BridgeSafetyGuard.validateReplyText(text)
        guard guardCheck.ok else {
            Logger.log("BRIDGE-BLOCK", "拦截外部发消息请求: reason=\(guardCheck.reason)")
            return BridgeResponse(statusCode: 400, body: ["ok": false, "error": "reply_text_blocked", "reason": guardCheck.reason])
        }

        return runOnScanQueueSync { [weak self] in
            guard let self = self else {
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "watcher_deallocated"])
            }
            if SwarmLauncherLock.isActive() {
                return BridgeResponse(statusCode: 409, body: ["ok": false, "busy": "launcher_lock", "error": "swarm_launcher_active"])
            }
            if !force && self.activeSwitchedConversation != nil {
                return BridgeResponse(statusCode: 409, body: ["ok": false, "busy": "approval_in_progress", "error": "approval_switch_in_progress"])
            }
            let wins = self.collectLiveWindows()
            guard !wins.isEmpty else {
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "no_target_windows"])
            }
            if !force && self.isUserActivelyInteracting(with: wins) {
                return BridgeResponse(statusCode: 409, body: ["ok": false, "busy": "user_interacting", "error": "user_is_interacting"])
            }

            let winTitles = wins.map { AXHelper.normalizeText(AXHelper.title($0)) }
            guard let resolved = self.resolveBridgeTarget(in: wins, conversationId: conversationId, title: title, allowScroll: true) else {
                return BridgeResponse(statusCode: 404, body: ["ok": false, "error": "conversation_not_found"])
            }
            let entry = resolved.entry
            if self.config.isConversationExcluded(id: entry.info.id, title: entry.info.title) {
                return BridgeResponse(statusCode: 403, body: ["ok": false, "error": "conversation_excluded"])
            }

            let uiSnap = self.snapshotUI()
            let prevId = uiSnap.currentOpenId
            let prevTitle = uiSnap.currentOpenTitle
            let alreadyOpen = entry.info.isSelected || AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: winTitles)
            var switched = false

            if !alreadyOpen {
                let ok = SwarmSidebarScanner.activateEntry(
                    entry,
                    scrollBar: resolved.scrollBar,
                    windowsProvider: { [weak self] in self?.collectLiveWindows() ?? wins },
                    findLiveSidebarButton: { [weak self] cid, tlow in
                        self?.findLiveSidebarConversationButton(targetId: cid, targetTitleLower: tlow)
                    }
                )
                guard ok else {
                    return BridgeResponse(statusCode: 409, body: ["ok": false, "error": "switch_failed"])
                }
                switched = true
                usleep(500_000)
            }

            let liveWins = self.collectLiveWindows()
            let liveTitles = liveWins.map { AXHelper.normalizeText(AXHelper.title($0)) }
            if !AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: liveTitles) {
                if switched {
                    self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: returnToPrevious)
                }
                return BridgeResponse(statusCode: 409, body: ["ok": false, "error": "window_title_mismatch"])
            }

            let chatSnap = SwarmChatInspector.inspectActiveChat(in: liveWins)
            if chatSnap.isStreaming {
                if switched {
                    self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: returnToPrevious)
                }
                return BridgeResponse(statusCode: 409, body: ["ok": false, "error": "already_streaming"])
            }
            if !chatSnap.composerDraftEmpty {
                if switched {
                    self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: returnToPrevious)
                }
                return BridgeResponse(statusCode: 409, body: ["ok": false, "error": "composer_not_empty"])
            }
            if let hard = SwarmResumeJudge.hardPreFilterSnapshot(chatSnap) {
                if switched {
                    self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: returnToPrevious)
                }
                Logger.log("BRIDGE-BLOCK", "AX 桥接硬拦截发送「\(entry.info.title)」: \(hard.reason)")
                return BridgeResponse(statusCode: 409, body: [
                    "ok": false,
                    "error": "hard_filter_blocked",
                    "hard_filter": self.serializeHardFilter(hard)
                ])
            }

            let res = SwarmChatInspector.sendBackgroundReply(
                text: guardCheck.cleaned,
                in: liveWins,
                dryRun: dryRun || self.config.dryRun
            )
            if switched {
                self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: returnToPrevious)
            }
            if res.sent {
                Logger.log("BRIDGE-REPLY", "Supervisor 通过 AX Bridge 向「\(entry.info.title)」发送: \(res.note)")
                self.onEvent("SWARM_RESUMED", "Supervisor 续跑「\(entry.info.title)」", nil)
                return BridgeResponse(statusCode: 200, body: [
                    "ok": true,
                    "sent": true,
                    "note": res.note,
                    "entry": self.serializeSidebarEntry(entry.info)
                ])
            } else {
                Logger.log("BRIDGE-WARN", "AX Bridge 向「\(entry.info.title)」发送失败: \(res.note)")
                return BridgeResponse(statusCode: 409, body: [
                    "ok": false,
                    "sent": false,
                    "error": "send_failed",
                    "note": res.note
                ])
            }
        }
    }

    func bridgeClearBlueDot(
        conversationId: String?,
        title: String?,
        force: Bool,
        returnToPrevious: Bool
    ) -> BridgeResponse {
        return runOnScanQueueSync { [weak self] in
            guard let self = self else {
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "watcher_deallocated"])
            }
            if SwarmLauncherLock.isActive() {
                return BridgeResponse(statusCode: 409, body: ["ok": false, "busy": "launcher_lock", "error": "swarm_launcher_active"])
            }
            if !force && self.activeSwitchedConversation != nil {
                return BridgeResponse(statusCode: 409, body: ["ok": false, "busy": "approval_in_progress", "error": "approval_switch_in_progress"])
            }
            let wins = self.collectLiveWindows()
            guard !wins.isEmpty else {
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "no_target_windows"])
            }
            if !force && self.isUserActivelyInteracting(with: wins) {
                return BridgeResponse(statusCode: 409, body: ["ok": false, "busy": "user_interacting", "error": "user_is_interacting"])
            }

            let winTitles = wins.map { AXHelper.normalizeText(AXHelper.title($0)) }
            guard let resolved = self.resolveBridgeTarget(in: wins, conversationId: conversationId, title: title, allowScroll: true) else {
                return BridgeResponse(statusCode: 404, body: ["ok": false, "error": "conversation_not_found"])
            }
            let entry = resolved.entry
            let uiSnap = self.snapshotUI()
            let prevId = uiSnap.currentOpenId
            let prevTitle = uiSnap.currentOpenTitle
            let alreadyOpen = entry.info.isSelected || AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: winTitles)
            var switched = false

            if !alreadyOpen {
                let ok = SwarmSidebarScanner.activateEntry(
                    entry,
                    scrollBar: resolved.scrollBar,
                    windowsProvider: { [weak self] in self?.collectLiveWindows() ?? wins },
                    findLiveSidebarButton: { [weak self] cid, tlow in
                        self?.findLiveSidebarConversationButton(targetId: cid, targetTitleLower: tlow)
                    }
                )
                guard ok else {
                    return BridgeResponse(statusCode: 409, body: ["ok": false, "error": "switch_failed"])
                }
                switched = true
                usleep(450_000)
            }

            let liveWins = self.collectLiveWindows()
            let chatSnap = SwarmChatInspector.inspectActiveChat(in: liveWins)
            let hard = SwarmResumeJudge.hardPreFilterSnapshot(chatSnap)
            if switched {
                self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: returnToPrevious)
            }
            Logger.log("BRIDGE-CLEAR", "Supervisor 已点阅清理蓝点「\(entry.info.title)」\(hard != nil ? " [hard=\(hard!.source)]" : "")")
            return BridgeResponse(statusCode: 200, body: [
                "ok": true,
                "cleared": true,
                "entry": self.serializeSidebarEntry(entry.info),
                "is_streaming": chatSnap.isStreaming,
                "error_banner": chatSnap.errorBanner ?? "",
                "hard_filter": self.serializeHardFilter(hard)
            ])
        }
    }
}

// ============================================================================
// MARK: - 进程生命周期管理（支持目标 App 启动/重启自动重连）
// ============================================================================

final class ProcessMonitor {
    private var config: Config
    private var safetyGuard: SafetyGuard
    private let watchersLock = NSLock()
    private var watchers: [pid_t: AppWatcher] = [:]
    private var observers: [NSObjectProtocol] = []
    private(set) var isRunning: Bool = false
    var onEvent: ((String, String, PendingReviewItem?) -> Void)?
    var onStateChanged: (() -> Void)?

    var attachedPIDs: [pid_t] {
        watchersLock.lock()
        defer { watchersLock.unlock() }
        return Array(watchers.keys).sorted()
    }

    private func primaryWatcher() -> AppWatcher? {
        watchersLock.lock()
        defer { watchersLock.unlock() }
        return watchers.values
            .filter { !$0.app.isTerminated }
            .sorted { lhs, rhs in
                let lReg = (lhs.app.activationPolicy == .regular)
                let rReg = (rhs.app.activationPolicy == .regular)
                if lReg != rReg { return lReg }
                return lhs.app.processIdentifier > rhs.app.processIdentifier
            }
            .first
    }

    private func parseBoolArg(_ body: [String: Any], key: String, defaultVal: Bool) -> Bool {
        if let b = body[key] as? Bool { return b }
        if let n = body[key] as? Int { return n != 0 }
        if let s = body[key] as? String {
            let low = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if low == "1" || low == "true" || low == "yes" { return true }
            if low == "0" || low == "false" || low == "no" { return false }
        }
        return defaultVal
    }

    func handleBridgeRequest(method: String, path: String, body: [String: Any]) -> BridgeResponse {
        if method == "GET" && path == "/health" {
            return BridgeResponse(statusCode: 200, body: [
                "ok": true,
                "pid": Int(ProcessInfo.processInfo.processIdentifier),
                "authorized": AXIsProcessTrusted(),
                "attached_pids": attachedPIDs.map { Int($0) },
                "target_app": config.appName,
                "launcher_lock_active": SwarmLauncherLock.isActive(),
                "external_supervisor_active": ExternalSupervisorLease.isActive(),
                "bridge_port": Int(LocalAXBridgeServer.defaultPort)
            ])
        }

        guard AXIsProcessTrusted() else {
            return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "accessibility_not_authorized"])
        }
        guard let watcher = primaryWatcher() else {
            return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "target_app_not_attached"])
        }

        switch (method, path) {
        case ("GET", "/sidebar"):
            let allowScroll = parseBoolArg(body, key: "allow_scroll", defaultVal: false)
            return watcher.bridgeListSidebar(allowScroll: allowScroll)
        case ("POST", "/inspect-chat"):
            return watcher.bridgeInspectChat(
                conversationId: body["conversation_id"] as? String,
                title: body["title"] as? String,
                force: parseBoolArg(body, key: "force", defaultVal: false),
                returnToPrevious: parseBoolArg(body, key: "return_to_previous", defaultVal: true),
                allowScroll: parseBoolArg(body, key: "allow_scroll", defaultVal: true)
            )
        case ("POST", "/send-reply"):
            return watcher.bridgeSendReply(
                conversationId: body["conversation_id"] as? String,
                title: body["title"] as? String,
                text: (body["text"] as? String) ?? "",
                force: parseBoolArg(body, key: "force", defaultVal: false),
                returnToPrevious: parseBoolArg(body, key: "return_to_previous", defaultVal: true),
                dryRun: parseBoolArg(body, key: "dry_run", defaultVal: false)
            )
        case ("POST", "/clear-blue-dot"):
            return watcher.bridgeClearBlueDot(
                conversationId: body["conversation_id"] as? String,
                title: body["title"] as? String,
                force: parseBoolArg(body, key: "force", defaultVal: false),
                returnToPrevious: parseBoolArg(body, key: "return_to_previous", defaultVal: true)
            )
        case ("POST", "/launch-workers"):
            return handleBridgeLaunchWorkers(body: body)
        default:
            return BridgeResponse(statusCode: 404, body: ["ok": false, "error": "not_found", "path": path])
        }
    }

    /// 代理运行本地 swarm-window-launcher：继承 GeminiAXBridge.app 的 macOS 辅助功能 TCC 授权，
    /// 使 launchd 常驻的 swarm-dashboard 无需给 /usr/local/bin/node 单独授 TCC 即可稳定开窗。
    private func handleBridgeLaunchWorkers(body: [String: Any]) -> BridgeResponse {
        guard let workers = body["workers"] as? [[String: Any]], !workers.isEmpty, workers.count <= 5 else {
            return BridgeResponse(statusCode: 400, body: ["ok": false, "code": "INVALID_WORKER_COUNT", "message": "workers must contain 1..5 items"])
        }
        let binPath = "/opt/homebrew/lib/gemini-mcp/bin/swarm-window-launcher"
        guard FileManager.default.isExecutableFile(atPath: binPath) else {
            return BridgeResponse(statusCode: 503, body: ["ok": false, "code": "LAUNCHER_BINARY_MISSING", "message": "swarm-window-launcher not found"])
        }
        guard let payloadData = try? JSONSerialization.data(withJSONObject: body, options: []) else {
            return BridgeResponse(statusCode: 400, body: ["ok": false, "code": "INVALID_PAYLOAD", "message": "failed to encode launch payload"])
        }

        let ignoreKeyboardGuard = parseBoolArg(body, key: "ignoreKeyboardGuard", defaultVal: false)
            || parseBoolArg(body, key: "force", defaultVal: false)
        if !ignoreKeyboardGuard && AXHelper.isKeyboardActive(graceSeconds: 5.0) {
            return BridgeResponse(statusCode: 409, body: [
                "ok": false,
                "code": "USER_KEYBOARD_ACTIVE",
                "message": "检测到键盘有按键按下或 5 秒内有键盘活动，已延后拉起窗口防打断输入"
            ])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binPath)
        proc.arguments = ["--launch"]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["SWARM_STUCK_KEYCODES"] = AXHelper.stuckKeyCodesCSV()
        if ignoreKeyboardGuard {
            env["SWARM_IGNORE_KEYBOARD_GUARD"] = "1"
        }
        proc.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        do {
            try proc.run()
        } catch {
            return BridgeResponse(statusCode: 500, body: ["ok": false, "code": "LAUNCHER_EXEC_FAILED", "message": error.localizedDescription])
        }

        stdinPipe.fileHandleForWriting.write(payloadData)
        try? stdinPipe.fileHandleForWriting.close()

        let sem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in sem.signal() }
        let timeoutSec = max(45.0, Double(workers.count) * 16.0)
        if sem.wait(timeout: .now() + timeoutSec) == .timedOut {
            proc.terminate()
            return BridgeResponse(statusCode: 504, body: ["ok": false, "code": "LAUNCHER_TIMEOUT", "message": "swarm-window-launcher timed out"])
        }

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errStr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if let parsed = try? JSONSerialization.jsonObject(with: outData) as? [String: Any] {
            let ok = (parsed["ok"] as? Bool) ?? false
            Logger.log("BRIDGE-LAUNCH", "通过 AX Bridge 代理开窗完成: count=\(workers.count) ok=\(ok) code=\(parsed["code"] ?? "")")
            if ok {
                let results = (parsed["results"] as? [[String: Any]]) ?? []
                let launched = results.filter { ($0["submitted"] as? Bool) == true || ($0["status"] as? String) == "launched" }.count
                let inc = max(1, launched)
                for _ in 0..<inc {
                    onEvent?("SWARM_RESPAWNED", "代理新开 \(inc) 个窗口", nil)
                }
            }
            return BridgeResponse(statusCode: ok ? 200 : 422, body: parsed)
        }
        let outStr = String(data: outData, encoding: .utf8) ?? ""
        Logger.log("BRIDGE-WARN", "AX Bridge 代理开窗异常输出: exit=\(proc.terminationStatus) err=\(errStr.prefix(160))")
        return BridgeResponse(statusCode: 500, body: [
            "ok": false,
            "code": "LAUNCHER_EXEC_FAILED",
            "message": !errStr.isEmpty ? errStr : (!outStr.isEmpty ? outStr : "exit \(proc.terminationStatus)")
        ])
    }

    init(config: Config) {
        self.config = config
        self.safetyGuard = SafetyGuard(config: config)
    }

    func resetAllRateLimits() {
        for (_, w) in watchers { w.resetRateLimit() }
    }

    func resetAllQuarantined() {
        for (_, w) in watchers { w.resetQuarantinedConversations() }
    }

    func expandAllSidebars() {
        for (_, w) in watchers { w.expandSidebarManually() }
    }

    func triggerSwarmResumeScanNow() {
        for (_, w) in watchers { w.triggerSwarmResumeScanNow() }
    }

    func resetSwarmResumeLimits() {
        for (_, w) in watchers { w.resetSwarmResumeLimits() }
    }

    func focusConversation(conversationId: String?, conversationTitle: String? = nil) {
        primaryWatcher()?.focusConversation(conversationId: conversationId, conversationTitle: conversationTitle)
    }

    var primaryUISnapshot: WatcherUISnapshot {
        primaryWatcher()?.snapshotUI() ?? WatcherUISnapshot()
    }

    var totalQuarantinedCount: Int {
        watchers.values.reduce(0) { $0 + $1.quarantinedCount }
    }

    func updateConfig(_ newConfig: Config, restartIfRunning: Bool = true) {
        let wasRunning = isRunning
        stopAll()
        self.config = newConfig
        self.safetyGuard = SafetyGuard(config: newConfig)
        if wasRunning && restartIfRunning {
            start()
        }
    }

    func start() {
        guard !isRunning else { return }
        let target = config.appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            Logger.log("WAIT", "尚未设置 target_app_name，请在菜单栏「选择目标应用」或编辑 config.json。")
            onStateChanged?()
            return
        }

        isRunning = true
        Logger.log(
            "START",
            "开始监听 | TARGET_APP_NAME=\"\(target)\" | policy=\(config.policy.mode) | TARGET_BUTTON_TITLES=\(config.buttonTitles) | debounce=\(config.debounceMs)ms | dryRun=\(config.dryRun)"
        )

        attachExistingTargets()
        if watchers.isEmpty {
            Logger.log("WAIT", "目标应用 \"\(target)\" 当前未运行，等待其启动后自动挂载...")
        }

        let nc = NSWorkspace.shared.notificationCenter
        let launchObs = nc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let self = self,
                  let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            if self.matchesTarget(app) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    self.attach(app)
                    self.onStateChanged?()
                }
            }
        }

        let termObs = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let self = self,
                  let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self.watchersLock.lock()
            let removed = self.watchers.removeValue(forKey: app.processIdentifier)
            self.watchersLock.unlock()
            if let watcher = removed {
                watcher.stop()
                self.onStateChanged?()
            }
        }

        observers = [launchObs, termObs]
        onStateChanged?()
    }

    func stopAll() {
        watchersLock.lock()
        let activeWatchers = Array(watchers.values)
        watchers.removeAll()
        watchersLock.unlock()
        guard isRunning || !activeWatchers.isEmpty || !observers.isEmpty else { return }
        isRunning = false
        for obs in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        observers.removeAll()
        for watcher in activeWatchers {
            watcher.stop()
        }
        onStateChanged?()
    }

    private func matchesTarget(_ app: NSRunningApplication) -> Bool {
        return isEligibleTargetApp(app, matching: config.appName)
    }

    private func attachExistingTargets() {
        for app in findTargetApps(matching: config.appName) {
            attach(app)
        }
    }

    private func attach(_ app: NSRunningApplication) {
        guard isEligibleTargetApp(app, matching: config.appName) else { return }
        let pid = app.processIdentifier
        watchersLock.lock()
        let exists = (watchers[pid] != nil)
        watchersLock.unlock()
        guard !exists, !app.isTerminated else { return }
        let watcher = AppWatcher(app: app, config: config, safetyGuard: safetyGuard) { [weak self] kind, summary, review in
            self?.onEvent?(kind, summary, review)
        }
        if watcher.start() {
            var staleWatchers: [AppWatcher] = []
            watchersLock.lock()
            watchers[pid] = watcher
            if app.activationPolicy == .regular {
                let stalePIDs = watchers.compactMap { (k, w) -> pid_t? in
                    guard k != pid else { return nil }
                    return (w.app.isTerminated || w.app.activationPolicy != .regular) ? k : nil
                }
                for stalePID in stalePIDs {
                    if let removed = watchers.removeValue(forKey: stalePID) {
                        staleWatchers.append(removed)
                    }
                }
            }
            watchersLock.unlock()
            for stale in staleWatchers {
                stale.stop()
            }
        }
    }
}

// ============================================================================
// MARK: - macOS 菜单栏常驻控制器（含拦截角标提醒、分级策略切换与熔断重置）
// ============================================================================

final class MenuBarController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var config: Config
    private let monitor: ProcessMonitor
    private var bridgeServer: LocalAXBridgeServer?
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var stats = RuntimeStats()
    private var pendingReviews: [PendingReviewItem] = []

    private var isAuthorized: Bool = false
    private var isPaused: Bool = false
    private var authPollTimer: Timer?

    init(config: Config) {
        self.config = config
        self.monitor = ProcessMonitor(config: config)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let duplicates = NSRunningApplication.runningApplications(withBundleIdentifier: APP_BUNDLE_ID)
            .filter { $0.processIdentifier != myPID && !$0.isTerminated }
        if !duplicates.isEmpty {
            Logger.log("INFO", "检测到 GeminiAXBridge 已在菜单栏运行，跳过重复启动。")
            NSApp.terminate(nil)
            return
        }

        installStandardEditMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        monitor.onEvent = { [weak self] kind, summary, reviewItem in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch kind {
                case "PRESSED":
                    self.stats.pressedCount += 1
                    self.stats.rateLimitTripped = false
                case "SWITCH", "RETURN":
                    self.stats.switchedCount += 1
                case "SWARM_RESUMED":
                    self.stats.swarmResumedCount += 1
                case "SWARM_WOKEN":
                    self.stats.swarmWokenCount += 1
                case "SWARM_RESPAWNED":
                    self.stats.swarmRespawnedCount += 1
                case "SWARM_INFO":
                    break
                case "DRY-RUN":
                    self.stats.dryRunCount += 1
                case "BLOCKED", "ALERT":
                    let alreadyPending = (reviewItem != nil) && self.pendingReviews.contains { $0.key == reviewItem!.key }
                    if let item = reviewItem {
                        self.pendingReviews.removeAll { $0.key == item.key }
                        self.pendingReviews.insert(item, at: 0)
                        if self.pendingReviews.count > 6 {
                            self.pendingReviews = Array(self.pendingReviews.prefix(6))
                        }
                    }
                    if !alreadyPending {
                        if kind == "BLOCKED" { self.stats.blockedCount += 1 }
                        self.stats.unreadAlertCount += 1
                        if self.config.policy.notifyOnBlock {
                            NSSound(named: "Tink")?.play()
                        }
                    }
                case "RATE_LIMIT":
                    self.stats.blockedCount += 1
                    self.stats.unreadAlertCount += 1
                    self.stats.rateLimitTripped = true
                    if let item = reviewItem {
                        self.pendingReviews.removeAll { $0.key == item.key }
                        self.pendingReviews.insert(item, at: 0)
                    }
                    if self.config.policy.notifyOnBlock {
                        NSSound(named: "Basso")?.play()
                    }
                case "CLEAR_CONV_REVIEWS":
                    let parts = summary.components(separatedBy: "\t")
                    let resolvedId = parts.first ?? ""
                    let resolvedTitle = parts.count > 1 ? parts[1] : ""
                    let beforeCount = self.pendingReviews.count
                    self.pendingReviews.removeAll { item in
                        if !resolvedId.isEmpty && item.key == "stale:\(resolvedId)" { return true }
                        guard !item.isErrorAlert && item.tier != "RATE_LIMIT" else { return false }
                        if !resolvedId.isEmpty && item.conversationId == resolvedId { return true }
                        if item.conversationId == nil && !resolvedTitle.isEmpty && item.conversationTitle == resolvedTitle { return true }
                        return false
                    }
                    if self.pendingReviews.count != beforeCount {
                        if self.pendingReviews.isEmpty {
                            self.stats.unreadAlertCount = 0
                        } else {
                            self.stats.unreadAlertCount = min(self.stats.unreadAlertCount, self.pendingReviews.count)
                        }
                        self.updateStatusIcon()
                    }
                    return
                default:
                    break
                }
                self.stats.lastEventSummary = summary
                self.updateStatusIcon()
            }
        }
        monitor.onStateChanged = { [weak self] in
            DispatchQueue.main.async {
                self?.updateStatusIcon()
            }
        }

        bridgeServer = LocalAXBridgeServer { [weak self] method, path, body in
            guard let self = self else {
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "controller_unavailable"])
            }
            return self.monitor.handleBridgeRequest(method: method, path: path, body: body)
        }
        bridgeServer?.start()

        isAuthorized = AXHelper.checkAccessibilityPermission(prompt: true)
        if isAuthorized {
            Logger.log("APP", "已获得辅助功能权限，菜单栏常驻监听启动。")
            startMonitoringIfReady()
        } else {
            Logger.log("APP", "尚未获得「辅助功能」权限，已启动自动检测（授权打开后将自动开始监听，无需重启）。")
            startAuthPolling()
        }
        updateStatusIcon()
    }

    func applicationWillTerminate(_ notification: Notification) {
        authPollTimer?.invalidate()
        bridgeServer?.stop()
        bridgeServer = nil
        monitor.stopAll()
        Logger.log("EXIT", "GeminiAXBridge 已安全退出。")
    }

    private func startAuthPolling() {
        authPollTimer?.invalidate()
        authPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            if AXIsProcessTrusted() {
                timer.invalidate()
                self.authPollTimer = nil
                self.isAuthorized = true
                Logger.log("APP", "检测到「辅助功能」权限已授予，自动启动监听！")
                self.startMonitoringIfReady()
                self.updateStatusIcon()
            }
        }
    }

    private func startMonitoringIfReady() {
        guard isAuthorized, !isPaused else { return }
        if config.appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            config.appName = "Gemini"
            monitor.updateConfig(config, restartIfRunning: false)
        }
        monitor.start()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let appLabel = config.appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Gemini" : config.appName
        let symbolName: String
        let tooltip: String
        if !isAuthorized {
            symbolName = "exclamationmark.shield"
            tooltip = "\(appLabel) 助手：需要开启辅助功能权限"
        } else if stats.rateLimitTripped {
            symbolName = "exclamationmark.octagon.fill"
            tooltip = "\(appLabel) 助手：已触发频率保护"
        } else if isPaused {
            symbolName = "pause.circle"
            tooltip = "\(appLabel) 助手：已暂停"
        } else if config.dryRun {
            symbolName = "eye"
            tooltip = "\(appLabel) 助手：试运行中"
        } else if stats.unreadAlertCount > 0 {
            symbolName = "shield.lefthalf.filled"
            tooltip = "\(appLabel) 助手：有 \(stats.unreadAlertCount) 项待确认"
        } else {
            symbolName = "hand.tap.fill"
            tooltip = "\(appLabel) 助手：运行中"
        }

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip) {
            img.isTemplate = true
            button.image = img
            button.title = stats.unreadAlertCount > 0 ? " ⚠\(stats.unreadAlertCount)" : ""
        } else {
            button.image = nil
            button.title = stats.unreadAlertCount > 0 ? "AX⚠\(stats.unreadAlertCount)" : (isAuthorized ? "AX" : "AX!")
        }
        button.toolTip = tooltip
    }

    func menuWillOpen(_ menu: NSMenu) {
        if stats.unreadAlertCount > 0 {
            stats.unreadAlertCount = 0
            updateStatusIcon()
        }
        menu.removeAllItems()

        let appLabel = config.appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Gemini" : config.appName
        let statusTitle: String
        if !isAuthorized {
            statusTitle = "🔴 需开启「辅助功能」权限"
        } else if stats.rateLimitTripped {
            statusTitle = "🛑 已触发频率保护"
        } else if isPaused {
            statusTitle = "⏸ 已暂停 · \(appLabel)"
        } else if config.dryRun {
            statusTitle = "🟡 试运行 · \(appLabel)"
        } else if monitor.attachedPIDs.isEmpty {
            statusTitle = "🟠 等待启动 · \(appLabel)"
        } else {
            statusTitle = "🟢 运行中 · \(appLabel)"
        }

        let header = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let isStrictMode = (config.policy.mode == "allowlist_tiered")
        let policyLabel = isStrictMode ? "严格安全模式" : "全自动模式"
        let delaySuffix: String = {
            guard config.humanDelayMaxMs > 0 else { return "" }
            let lo = Double(config.humanDelayMinMs) / 1000.0
            let hi = Double(config.humanDelayMaxMs) / 1000.0
            let loStr = lo.rounded() == lo ? "\(Int(lo))" : String(format: "%.1f", lo)
            let hiStr = hi.rounded() == hi ? "\(Int(hi))" : String(format: "%.1f", hi)
            return " · 延迟 \(loStr)-\(hiStr)s"
        }()
        let modeLine = NSMenuItem(title: "    模式：\(policyLabel)\(delaySuffix) · 限流 \(config.policy.maxClicksPerMinute)/分", action: nil, keyEquivalent: "")
        modeLine.isEnabled = false
        menu.addItem(modeLine)

        let supervisorOnline = ExternalSupervisorLease.isActive()
        let pendingCardCount = readPendingBoardCardCount()
        let bridgeLabel: String = {
            let supText = supervisorOnline ? "Supervisor 接管中" : "看板服务未连接"
            let cardText = pendingCardCount > 0 ? "（待确认 \(pendingCardCount)）" : ""
            return "    桥接：AX :\(LocalAXBridgeServer.defaultPort) 在线 · \(supText)\(cardText)"
        }()
        let bridgeLine = NSMenuItem(title: bridgeLabel, action: nil, keyEquivalent: "")
        bridgeLine.isEnabled = false
        menu.addItem(bridgeLine)

        let statLine = NSMenuItem(
            title: "    统计：放行 \(stats.pressedCount) · 续跑 \(stats.swarmResumedCount) · 新窗 \(stats.swarmRespawnedCount) · 拦截 \(stats.blockedCount)",
            action: nil,
            keyEquivalent: ""
        )
        statLine.isEnabled = false
        menu.addItem(statLine)

        let lastLine = NSMenuItem(title: "    最近：\(AXHelper.normalizeText(stats.lastEventSummary, maxLength: 48))", action: nil, keyEquivalent: "")
        lastLine.isEnabled = false
        menu.addItem(lastLine)

        menu.addItem(NSMenuItem.separator())

        if !isAuthorized {
            let authItem = NSMenuItem(title: "打开「辅助功能」设置...", action: #selector(openAccessibilitySettings), keyEquivalent: "")
            authItem.target = self
            menu.addItem(authItem)
            menu.addItem(NSMenuItem.separator())
        }

        if stats.rateLimitTripped {
            let resetRL = NSMenuItem(title: "恢复自动点击", action: #selector(resetRateLimit), keyEquivalent: "")
            resetRL.target = self
            menu.addItem(resetRL)
            menu.addItem(NSMenuItem.separator())
        }

        // 侧边栏收起告警与一键展开
        let uiSnap = monitor.primaryUISnapshot
        if isAuthorized && !isPaused && config.autoSwitchFlaggedConversations && uiSnap.sidebarCollapsed {
            let expandItem = NSMenuItem(
                title: "⚠️ 展开左侧对话栏",
                action: #selector(expandSidebar),
                keyEquivalent: ""
            )
            expandItem.target = self
            menu.addItem(expandItem)
            menu.addItem(NSMenuItem.separator())
        }

        // 待确认操作列表
        if !pendingReviews.isEmpty {
            let revHeader = NSMenuItem(title: "⚠️ 待确认 (\(pendingReviews.count))", action: nil, keyEquivalent: "")
            revHeader.isEnabled = false
            menu.addItem(revHeader)

            for item in pendingReviews {
                let prefix = item.isErrorAlert ? "❗" : "🛡"
                let mainLabel: String
                if let tn = item.toolName, !item.isErrorAlert {
                    mainLabel = "\(prefix) \(item.conversationTitle) · \(tn)"
                } else {
                    mainLabel = "\(prefix) \(item.conversationTitle) · \(item.reason)"
                }
                let rowItem = NSMenuItem(title: AXHelper.normalizeText(mainLabel, maxLength: 56), action: nil, keyEquivalent: "")
                let sub = NSMenu()

                let reasonInfo = NSMenuItem(title: "原因：\(AXHelper.normalizeText(item.reason, maxLength: 56))", action: nil, keyEquivalent: "")
                reasonInfo.isEnabled = false
                sub.addItem(reasonInfo)
                sub.addItem(NSMenuItem.separator())

                let jump = NSMenuItem(title: "跳转至该对话", action: #selector(jumpToReviewItem(_:)), keyEquivalent: "")
                jump.target = self
                jump.representedObject = item
                sub.addItem(jump)

                if let tn = item.toolName,
                   !item.isErrorAlert,
                   item.tier == "L4-UnknownTool",
                   !config.policy.alwaysBlockTools.contains(SecurityPolicy.normalizeToolKey(tn)) {
                    let allowTool = NSMenuItem(title: "信任「\(tn)」", action: #selector(whitelistToolFromReview(_:)), keyEquivalent: "")
                    allowTool.target = self
                    allowTool.representedObject = item
                    sub.addItem(allowTool)
                }

                let dismiss = NSMenuItem(title: "忽略", action: #selector(dismissReviewItem(_:)), keyEquivalent: "")
                dismiss.target = self
                dismiss.representedObject = item.key
                sub.addItem(dismiss)

                rowItem.submenu = sub
                menu.addItem(rowItem)
            }

            let clearAll = NSMenuItem(title: "清空待确认", action: #selector(clearAllReviews), keyEquivalent: "")
            clearAll.target = self
            menu.addItem(clearAll)
            menu.addItem(NSMenuItem.separator())
        }

        let dashboardTitle = pendingCardCount > 0
            ? "打开 Swarm 看板（\(pendingCardCount) 项待确认）"
            : "打开 Swarm 看板 (127.0.0.1:56432)"
        let openDashItem = NSMenuItem(
            title: dashboardTitle,
            action: #selector(openSwarmDashboard),
            keyEquivalent: "o"
        )
        openDashItem.target = self
        menu.addItem(openDashItem)

        let pauseItem = NSMenuItem(
            title: isPaused ? "恢复自动点击" : "暂停自动点击",
            action: #selector(togglePause),
            keyEquivalent: "p"
        )
        pauseItem.target = self
        menu.addItem(pauseItem)

        menu.addItem(NSMenuItem.separator())

        let modeSectionHeader = NSMenuItem(title: "运行模式", action: nil, keyEquivalent: "")
        modeSectionHeader.isEnabled = false
        menu.addItem(modeSectionHeader)

        let autoModeItem = NSMenuItem(
            title: "全自动模式",
            action: #selector(selectAutoMode),
            keyEquivalent: "1"
        )
        autoModeItem.target = self
        autoModeItem.state = !isStrictMode ? .on : .off
        autoModeItem.toolTip = "拦截高危命令、敏感路径与权限扩大提示，其余自动放行"
        menu.addItem(autoModeItem)

        let strictModeItem = NSMenuItem(
            title: "严格安全模式",
            action: #selector(selectStrictMode),
            keyEquivalent: "2"
        )
        strictModeItem.target = self
        strictModeItem.state = isStrictMode ? .on : .off
        strictModeItem.toolTip = "仅自动放行已信任工具与安全命令，未登记工具需人工确认"
        menu.addItem(strictModeItem)

        // 审批节奏与限流预设子菜单
        let paceMenuItem = NSMenuItem(title: "审批节奏与限流", action: nil, keyEquivalent: "")
        let paceSubmenu = NSMenu()
        let pacePresets: [(title: String, minMs: Int, maxMs: Int, rpm: Int)] = [
            ("极速档 (0.6-1.8s · 20次/分)", 600, 1800, 20),
            ("均衡推荐档 (1.0-3.8s · 12次/分)", 1000, 3800, 12),
            ("保守拟人档 (1.5-5.0s · 8次/分)", 1500, 5000, 8),
        ]
        for (idx, preset) in pacePresets.enumerated() {
            let pItem = NSMenuItem(title: preset.title, action: #selector(selectPacePreset(_:)), keyEquivalent: "")
            pItem.target = self
            pItem.tag = idx
            let isCurrent = (config.humanDelayMinMs == preset.minMs && config.humanDelayMaxMs == preset.maxMs && config.policy.maxClicksPerMinute == preset.rpm)
            pItem.state = isCurrent ? .on : .off
            paceSubmenu.addItem(pItem)
        }
        paceMenuItem.submenu = paceSubmenu
        menu.addItem(paceMenuItem)

        menu.addItem(NSMenuItem.separator())

        // 排除对话管理
        let totalExcluded = config.excludedConversations.count + config.excludedConversationKeywords.count
        let exMenuTitle = totalExcluded > 0 ? "排除对话 (\(totalExcluded))" : "排除对话"
        let managedConvItem = NSMenuItem(title: exMenuTitle, action: nil, keyEquivalent: "")
        managedConvItem.toolTip = "默认托管全部对话，可按需添加不参与自动处理的对话"
        let convSubmenu = NSMenu()

        let curTitle = uiSnap.currentOpenTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !curTitle.isEmpty {
            let curKey = uiSnap.currentOpenId ?? curTitle
            let curExcluded = config.isConversationExcluded(id: uiSnap.currentOpenId, title: curTitle)
            let shortCur = AXHelper.normalizeText(curTitle, maxLength: 28)
            let quickTitle = curExcluded ? "恢复当前对话「\(shortCur)」" : "排除当前对话「\(shortCur)」"
            let quickItem = NSMenuItem(title: quickTitle, action: #selector(toggleCurrentConversationExcluded(_:)), keyEquivalent: "")
            quickItem.target = self
            quickItem.representedObject = [curKey, curTitle]
            convSubmenu.addItem(quickItem)
        }

        let addManualItem = NSMenuItem(title: "按关键词排除...", action: #selector(promptAddExcludedKeyword), keyEquivalent: "")
        addManualItem.target = self
        convSubmenu.addItem(addManualItem)

        if totalExcluded > 0 {
            convSubmenu.addItem(NSMenuItem.separator())
            let listHdr = NSMenuItem(title: "已排除", action: nil, keyEquivalent: "")
            listHdr.isEnabled = false
            convSubmenu.addItem(listHdr)

            for convKey in config.excludedConversations {
                let pretty = uiSnap.titleById[convKey] ?? convKey
                let item = NSMenuItem(
                    title: "移除 · \(AXHelper.normalizeText(pretty, maxLength: 36))",
                    action: #selector(removeExcludedConversation(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = convKey
                convSubmenu.addItem(item)
            }
            for kw in config.excludedConversationKeywords {
                let item = NSMenuItem(
                    title: "移除关键词 · \(AXHelper.normalizeText(kw, maxLength: 32))",
                    action: #selector(removeExcludedKeyword(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = kw
                convSubmenu.addItem(item)
            }

            convSubmenu.addItem(NSMenuItem.separator())
            let resetEx = NSMenuItem(title: "清空排除列表", action: #selector(clearExcludedConversations), keyEquivalent: "")
            resetEx.target = self
            convSubmenu.addItem(resetEx)
        }
        managedConvItem.submenu = convSubmenu
        menu.addItem(managedConvItem)

        let autoQuestionItem = NSMenuItem(
            title: "提问卡片默认选首项",
            action: #selector(toggleAutoSelectFirstQuestionOption),
            keyEquivalent: ""
        )
        autoQuestionItem.target = self
        autoQuestionItem.state = config.autoSelectFirstQuestionOption ? .on : .off
        autoQuestionItem.toolTip = "遇到多选澄清提问时，延迟后自动选择第 1 项并提交"
        menu.addItem(autoQuestionItem)

        let autoSwitchItem = NSMenuItem(
            title: "自动切换红旗对话",
            action: #selector(toggleAutoSwitchFlagged),
            keyEquivalent: "f"
        )
        autoSwitchItem.target = self
        autoSwitchItem.state = config.autoSwitchFlaggedConversations ? .on : .off
        autoSwitchItem.toolTip = "后台自动切换；操作鼠标、滚动或键盘时暂停切换，停顿 5 秒后再切"
        menu.addItem(autoSwitchItem)

        let returnPrevItem = NSMenuItem(
            title: "审批后返回原对话",
            action: #selector(toggleReturnPrevious),
            keyEquivalent: ""
        )
        returnPrevItem.target = self
        returnPrevItem.state = config.returnToPreviousConversation ? .on : .off
        menu.addItem(returnPrevItem)

        // 决策 AI 模型配置子菜单（由 SwarmSupervisor 实时共享读取 config.json，移除旧版内置续跑开关）
        let sr = config.swarmAutoResume
        let aiMenuTitle: String = {
            if sr.isLLMEnabled && sr.isLLMConfigured {
                let modelShort = AXHelper.normalizeText(sr.llmModel, maxLength: 18)
                return "决策 AI 模型 (\(modelShort))"
            }
            if sr.isLLMEnabled {
                return "决策 AI 模型 (待配置)"
            }
            return "决策 AI 模型 (纯规则)"
        }()
        let aiMenuItem = NSMenuItem(title: aiMenuTitle, action: nil, keyEquivalent: "")
        aiMenuItem.toolTip = "供 SwarmSupervisor 读取，用于研判中断会话是原地续跑、换新窗还是上报人工"
        let aiSubmenu = NSMenu()

        let judgeModeDesc: String = {
            if sr.isLLMEnabled && sr.isLLMConfigured {
                let modelShort = AXHelper.normalizeText(sr.llmModel, maxLength: 22)
                let effortSuffix = sr.llmReasoningEffort.isEmpty ? "" : " · \(sr.llmReasoningEffort)"
                return "当前：\(modelShort)\(effortSuffix)（Supervisor 共享）"
            }
            if sr.isLLMEnabled {
                return "当前：未填写 API（自动回退本地规则）"
            }
            return "当前：仅本地确定性规则"
        }()
        let aiStatusHdr = NSMenuItem(title: judgeModeDesc, action: nil, keyEquivalent: "")
        aiStatusHdr.isEnabled = false
        aiSubmenu.addItem(aiStatusHdr)
        aiSubmenu.addItem(NSMenuItem.separator())

        let toggleLLMItem = NSMenuItem(
            title: "启用决策 AI 模型",
            action: #selector(toggleSwarmResumeLLM),
            keyEquivalent: ""
        )
        toggleLLMItem.target = self
        toggleLLMItem.state = sr.isLLMEnabled ? .on : .off
        toggleLLMItem.toolTip = "开启后 SwarmSupervisor 将调用下方 OpenAI 兼容模型辅助决策，未开启则走纯规则"
        aiSubmenu.addItem(toggleLLMItem)

        let configLLMItem = NSMenuItem(
            title: "配置 API (URL / Key / Model / 推理强度)...",
            action: #selector(promptConfigureSwarmLLM),
            keyEquivalent: ""
        )
        configLLMItem.target = self
        aiSubmenu.addItem(configLLMItem)

        let testLLMItem = NSMenuItem(
            title: "测试 API 连通性",
            action: #selector(testSwarmRelayLLM),
            keyEquivalent: ""
        )
        testLLMItem.target = self
        testLLMItem.isEnabled = sr.isLLMConfigured
        aiSubmenu.addItem(testLLMItem)

        aiMenuItem.submenu = aiSubmenu
        menu.addItem(aiMenuItem)

        let qCount = monitor.totalQuarantinedCount
        if qCount > 0 {
            let resetQItem = NSMenuItem(
                title: "重新检测已跳过对话 (\(qCount))",
                action: #selector(resetQuarantined),
                keyEquivalent: ""
            )
            resetQItem.target = self
            menu.addItem(resetQItem)
        }

        let dryRunItem = NSMenuItem(
            title: "试运行模式",
            action: #selector(toggleDryRun),
            keyEquivalent: "d"
        )
        dryRunItem.target = self
        dryRunItem.state = config.dryRun ? .on : .off
        dryRunItem.toolTip = "仅记录日志，不执行实际点击"
        menu.addItem(dryRunItem)

        let loginItem = NSMenuItem(
            title: "开机自启",
            action: #selector(toggleLoginItem),
            keyEquivalent: ""
        )
        loginItem.target = self
        loginItem.state = LoginItemManager.isEnabled ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(NSMenuItem.separator())

        let advItem = NSMenuItem(title: "设置与日志", action: nil, keyEquivalent: "")
        let advSubmenu = NSMenu()

        let reloadItem = NSMenuItem(title: "重新加载配置", action: #selector(reloadConfig), keyEquivalent: "r")
        reloadItem.target = self
        advSubmenu.addItem(reloadItem)

        let openCfgItem = NSMenuItem(title: "编辑配置文件", action: #selector(openConfigFile), keyEquivalent: ",")
        openCfgItem.target = self
        advSubmenu.addItem(openCfgItem)

        let openLogItem = NSMenuItem(title: "查看 AX 运行日志", action: #selector(openLogFile), keyEquivalent: "l")
        openLogItem.target = self
        advSubmenu.addItem(openLogItem)

        let openDashLogItem = NSMenuItem(title: "查看 Swarm 看板日志", action: #selector(openDashboardLogFile), keyEquivalent: "")
        openDashLogItem.target = self
        advSubmenu.addItem(openDashLogItem)

        advSubmenu.addItem(NSMenuItem.separator())

        let inspectItem = NSMenuItem(title: "导出界面快照（调试）", action: #selector(triggerInspectDump), keyEquivalent: "i")
        inspectItem.target = self
        inspectItem.toolTip = "静默保存当前目标界面结构至 logs/inspect_dump.txt"
        advSubmenu.addItem(inspectItem)

        let resetStatsItem = NSMenuItem(title: "重置本次统计计数", action: #selector(resetMenuStats), keyEquivalent: "")
        resetStatsItem.target = self
        advSubmenu.addItem(resetStatsItem)

        let revealItem = NSMenuItem(title: "打开程序目录", action: #selector(revealProjectFolder), keyEquivalent: "")
        revealItem.target = self
        advSubmenu.addItem(revealItem)

        if isAuthorized {
            advSubmenu.addItem(NSMenuItem.separator())
            let authItem = NSMenuItem(title: "辅助功能设置...", action: #selector(openAccessibilitySettings), keyEquivalent: "")
            authItem.target = self
            advSubmenu.addItem(authItem)
        }
        advItem.submenu = advSubmenu
        menu.addItem(advItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "退出", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func togglePause() {
        isPaused.toggle()
        if isPaused {
            monitor.stopAll()
            Logger.log("APP", "用户已暂停自动监听。")
        } else {
            Logger.log("APP", "用户已恢复自动监听。")
            startMonitoringIfReady()
        }
        updateStatusIcon()
    }

    @objc private func selectAutoMode() {
        applySecurityMode("blacklist_only", label: "全自动模式")
    }

    @objc private func selectStrictMode() {
        applySecurityMode("allowlist_tiered", label: "严格安全模式")
    }

    private func applySecurityMode(_ mode: String, label: String) {
        guard config.policy.mode != mode else { return }
        config.policyConfig.mode = mode
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        Logger.log("CONFIG", "已切换运行模式: \(label) (\(mode))")
        stats.lastEventSummary = "已切换为\(label)"
        monitor.resetAllQuarantined()
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
        updateStatusIcon()
    }

    @objc private func toggleAutoSelectFirstQuestionOption() {
        config.autoSelectFirstQuestionOption.toggle()
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        Logger.log("CONFIG", "已切换提问卡片默认选首项: \(config.autoSelectFirstQuestionOption)")
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
        updateStatusIcon()
    }

    @objc private func toggleAutoSwitchFlagged() {
        config.autoSwitchFlaggedConversations.toggle()
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        Logger.log("CONFIG", "已切换自动切换红旗会话: \(config.autoSwitchFlaggedConversations)")
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
        updateStatusIcon()
    }

    @objc private func toggleReturnPrevious() {
        config.returnToPreviousConversation.toggle()
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        Logger.log("CONFIG", "已切换审批完自动切回原会话: \(config.returnToPreviousConversation)")
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
    }

    @objc private func toggleSwarmAutoResume() {
        let next = !config.swarmAutoResume.isEnabled
        config.swarmAutoResume.enabled = next
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        Logger.log("CONFIG", "已切换 Swarm 断点续跑: enabled=\(next)")
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
        updateStatusIcon()
    }

    @objc private func toggleSwarmRespawnFreshWindow() {
        let next = !config.swarmAutoResume.isRespawnFreshWindowEnabled
        config.swarmAutoResume.respawn_fresh_window_for_new_tasks = next
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        Logger.log("CONFIG", "已切换新任务自动换新窗口接力: respawn_fresh_window_for_new_tasks=\(next)")
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
        updateStatusIcon()
    }

    @objc private func toggleSwarmBlueDotGeneral() {
        let next = !config.swarmAutoResume.isBlueDotGeneralChatsEnabled
        config.swarmAutoResume.resume_blue_dot_general_chats = next
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        Logger.log("CONFIG", "已切换普通蓝点会话巡检: resume_blue_dot_general_chats=\(next)")
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
        updateStatusIcon()
    }

    @objc private func toggleSwarmAutoScrollSidebar() {
        let next = !config.swarmAutoResume.isAutoScrollSidebarEnabled
        config.swarmAutoResume.auto_scroll_sidebar = next
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        Logger.log("CONFIG", "已切换侧边栏自动滚动查找: auto_scroll_sidebar=\(next)")
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
        updateStatusIcon()
    }

    @objc private func triggerSwarmResumeNow() {
        Logger.log("SWARM", "用户手动触发「立即巡检并续跑中断会话」")
        stats.lastEventSummary = "正在巡检 Swarm 中断会话..."
        updateStatusIcon()
        monitor.triggerSwarmResumeScanNow()
    }

    @objc private func toggleSwarmResumeLLM() {
        let next = !config.swarmAutoResume.isLLMEnabled
        if next && !config.swarmAutoResume.isLLMConfigured {
            promptConfigureSwarmLLM()
            return
        }
        config.swarmAutoResume.llm_enabled = next
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        Logger.log("CONFIG", "已切换 Swarm 中转站 AI 判别: llm_enabled=\(next), model=\(config.swarmAutoResume.llmModel)")
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
        updateStatusIcon()
    }

    /// 为菜单栏无主窗口应用安装标准「编辑」菜单，确保弹窗输入框原生支持 ⌘V 粘贴 / ⌘C / ⌘X / ⌘A / ⌘Z
    private func installStandardEditMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func promptConfigureSwarmLLM() {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "配置中转站 AI 判别器"
        alert.informativeText = "支持任意 OpenAI 兼容中转站（可直接 ⌘V 粘贴）。推理强度通过标准 reasoning_effort 字段发送，配置仅保存在本机 config.json。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 390, height: 222))

        let urlLabel = NSTextField(labelWithString: "Base URL（支持根域名、/v1 或完整 /chat/completions）：")
        urlLabel.frame = NSRect(x: 0, y: 200, width: 390, height: 18)
        let urlField = NSTextField(frame: NSRect(x: 0, y: 172, width: 390, height: 24))
        urlField.placeholderString = "https://api.example.com/v1"
        urlField.stringValue = config.swarmAutoResume.llmBaseURL

        let keyLabel = NSTextField(labelWithString: "API Key：")
        keyLabel.frame = NSRect(x: 0, y: 146, width: 390, height: 18)
        let keyField = NSSecureTextField(frame: NSRect(x: 0, y: 118, width: 390, height: 24))
        keyField.placeholderString = "sk-..."
        keyField.stringValue = config.swarmAutoResume.llmApiKey

        let modelLabel = NSTextField(labelWithString: "模型名（Model）：")
        modelLabel.frame = NSRect(x: 0, y: 92, width: 390, height: 18)
        let modelField = NSTextField(frame: NSRect(x: 0, y: 64, width: 390, height: 24))
        modelField.placeholderString = "gemini-2.5-flash"
        modelField.stringValue = config.swarmAutoResume.llmModel

        let effortLabel = NSTextField(labelWithString: "推理强度（reasoning_effort，可点「测试连通性」验证是否识别）：")
        effortLabel.frame = NSRect(x: 0, y: 36, width: 390, height: 18)
        let effortPopup = NSPopUpButton(frame: NSRect(x: 0, y: 4, width: 390, height: 26), pullsDown: false)
        let effortOptions: [(value: String, title: String)] = [
            ("", "不传（模型默认，兼容性最好）"),
            ("none", "none（关闭推理，最快最省 token）"),
            ("minimal", "minimal（极低推理）"),
            ("low", "low（低推理 · 推荐用于判别）"),
            ("medium", "medium（中等推理）"),
            ("high", "high（高推理）"),
            ("xhigh", "xhigh（极高推理）")
        ]
        for opt in effortOptions {
            effortPopup.addItem(withTitle: opt.title)
        }
        let currentEffort = config.swarmAutoResume.llmReasoningEffort
        if let idx = effortOptions.firstIndex(where: { $0.value == currentEffort }) {
            effortPopup.selectItem(at: idx)
        }

        urlField.nextKeyView = keyField
        keyField.nextKeyView = modelField
        modelField.nextKeyView = effortPopup
        effortPopup.nextKeyView = urlField

        container.addSubview(urlLabel)
        container.addSubview(urlField)
        container.addSubview(keyLabel)
        container.addSubview(keyField)
        container.addSubview(modelLabel)
        container.addSubview(modelField)
        container.addSubview(effortLabel)
        container.addSubview(effortPopup)

        alert.accessoryView = container
        alert.window.initialFirstResponder = urlField

        if alert.runModal() == .alertFirstButtonReturn {
            let newURL = urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let newKey = keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let newModel = modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let selectedIdx = effortPopup.indexOfSelectedItem
            let newEffort = (selectedIdx >= 0 && selectedIdx < effortOptions.count) ? effortOptions[selectedIdx].value : ""

            config.swarmAutoResume.llm_base_url = newURL
            config.swarmAutoResume.llm_api_key = newKey
            config.swarmAutoResume.llm_model = newModel
            config.swarmAutoResume.llm_reasoning_effort = newEffort
            if config.swarmAutoResume.isLLMConfigured {
                config.swarmAutoResume.llm_enabled = true
            } else {
                config.swarmAutoResume.llm_enabled = false
            }
            ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
            let host = config.swarmAutoResume.resolvedChatCompletionsURL?.host ?? "(空)"
            Logger.log("CONFIG", "已更新 Swarm 中转站配置: enabled=\(config.swarmAutoResume.isLLMEnabled), host=\(host), model=\(newModel), reasoning_effort=\(newEffort.isEmpty ? "default" : newEffort)")
            if isAuthorized && !isPaused {
                monitor.updateConfig(config, restartIfRunning: true)
            }
            updateStatusIcon()
        }
    }

    @objc private func testSwarmRelayLLM() {
        let cfgSnapshot = config.swarmAutoResume
        stats.lastEventSummary = "正在测试中转站连通性..."
        updateStatusIcon()
        SwarmResumeJudge.testRelayConnection(cfg: cfgSnapshot) { [weak self] ok, detail in
            DispatchQueue.main.async {
                guard let self = self else { return }
                Logger.log("SWARM-LLM", "连通性测试 ok=\(ok): \(detail)")
                self.stats.lastEventSummary = ok ? "中转站连通正常" : "中转站测试失败"
                self.updateStatusIcon()
                NSApp.activate()
                let resAlert = NSAlert()
                resAlert.alertStyle = ok ? .informational : .warning
                resAlert.messageText = ok ? "中转站连通正常" : "中转站连通失败"
                resAlert.informativeText = detail
                resAlert.addButton(withTitle: "好的")
                resAlert.runModal()
            }
        }
    }

    @objc private func resetSwarmResumeLimits() {
        monitor.resetSwarmResumeLimits()
        Logger.log("SWARM", "用户已重置 Swarm 单任务续跑次数上限与等待人工冷却。")
        stats.lastEventSummary = "已重置 Swarm 续跑上限"
        updateStatusIcon()
    }

    @objc private func toggleCurrentConversationExcluded(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2 else { return }
        let convKey = pair[0]
        let convTitle = pair[1]
        if let idx = config.excludedConversations.firstIndex(of: convKey) {
            config.excludedConversations.remove(at: idx)
            Logger.log("CONFIG", "已恢复会话「\(convTitle)」自动托管")
        } else if let idx2 = config.excludedConversations.firstIndex(where: { $0.lowercased() == convTitle.lowercased() }) {
            config.excludedConversations.remove(at: idx2)
            Logger.log("CONFIG", "已恢复会话「\(convTitle)」自动托管")
        } else {
            config.excludedConversations.append(convKey)
            Logger.log("CONFIG", "已将当前会话「\(convTitle)」(\(convKey)) 加入免打扰")
        }
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
    }

    @objc private func promptAddExcludedKeyword() {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "添加排除关键词"
        alert.informativeText = "包含该关键词的对话将不参与自动切换与自动点击。"
        alert.addButton(withTitle: "添加")
        alert.addButton(withTitle: "取消")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.placeholderString = "输入对话标题或关键词"
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        if alert.runModal() == .alertFirstButtonReturn {
            let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty && !config.excludedConversationKeywords.contains(where: { $0.lowercased() == text.lowercased() }) {
                config.excludedConversationKeywords.append(text)
                ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
                Logger.log("CONFIG", "已手动添加排除关键词: \"\(text)\"")
                if isAuthorized && !isPaused {
                    monitor.updateConfig(config, restartIfRunning: true)
                }
            }
        }
    }

    @objc private func removeExcludedConversation(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        config.excludedConversations.removeAll { $0 == key }
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        Logger.log("CONFIG", "已移出免打扰会话: \(key)")
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
    }

    @objc private func removeExcludedKeyword(_ sender: NSMenuItem) {
        guard let kw = sender.representedObject as? String else { return }
        config.excludedConversationKeywords.removeAll { $0 == kw }
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        Logger.log("CONFIG", "已移出免打扰关键词: \"\(kw)\"")
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
    }

    @objc private func clearExcludedConversations() {
        config.excludedConversations.removeAll()
        config.excludedConversationKeywords.removeAll()
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        Logger.log("CONFIG", "已清空免打扰列表，恢复全部会话自动托管")
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
    }

    @objc private func expandSidebar() {
        monitor.expandAllSidebars()
    }

    @objc private func toggleLoginItem() {
        LoginItemManager.setEnabled(!LoginItemManager.isEnabled)
    }

    private static func looksLikeWorkspaceWriteTool(_ toolName: String) -> Bool {
        return SafetyGuard.looksLikeWriteTool(toolName)
    }

    @objc private func jumpToReviewItem(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? PendingReviewItem else { return }
        monitor.focusConversation(conversationId: item.conversationId, conversationTitle: item.conversationTitle)
    }

    @objc private func whitelistToolFromReview(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? PendingReviewItem,
              let toolName = item.toolName else { return }
        let key = SecurityPolicy.normalizeToolKey(toolName)
        if MenuBarController.looksLikeWorkspaceWriteTool(toolName) {
            var list = config.policyConfig.workspace_write_tools ?? (SecurityPolicyConfig.defaultPolicy().workspace_write_tools ?? [])
            if !list.contains(where: { SecurityPolicy.normalizeToolKey($0) == key }) {
                list.append(toolName)
                config.policyConfig.workspace_write_tools = list
                ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
                Logger.log("CONFIG", "已信任写入工具「\(toolName)」（已加入项目目录内允许写入列表并保存至 config.json）")
            }
        } else {
            var list = config.policyConfig.auto_allow_tools ?? (SecurityPolicyConfig.defaultPolicy().auto_allow_tools ?? [])
            if !list.contains(where: { SecurityPolicy.normalizeToolKey($0) == key }) {
                list.append(toolName)
                config.policyConfig.auto_allow_tools = list
                ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
                Logger.log("CONFIG", "已信任安全工具「\(toolName)」（已加入自动放行列表并保存至 config.json）")
            }
        }
        pendingReviews.removeAll { $0.key == item.key }
        monitor.resetAllQuarantined()
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
        updateStatusIcon()
    }

    @objc private func dismissReviewItem(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        pendingReviews.removeAll { $0.key == key }
        updateStatusIcon()
    }

    @objc private func clearAllReviews() {
        pendingReviews.removeAll()
        updateStatusIcon()
    }

    @objc private func resetQuarantined() {
        monitor.resetAllQuarantined()
        Logger.log("APP", "用户已重置已暂缓的红旗会话列表。")
        updateStatusIcon()
    }

    @objc private func toggleDryRun() {
        config.dryRun.toggle()
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        Logger.log("CONFIG", "已切换安全演练模式: dry_run=\(config.dryRun)")
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
        updateStatusIcon()
    }

    @objc private func resetRateLimit() {
        stats.rateLimitTripped = false
        monitor.resetAllRateLimits()
        Logger.log("APP", "用户已手动重置速率熔断计数。")
        updateStatusIcon()
    }

    @objc private func reloadConfig() {
        let overridePath = config.configPathOverride
        let cfgURL = config.effectiveConfigURL
        if let fc = ConfigStore.load(from: cfgURL) {
            var fresh = Config()
            fresh.configPathOverride = overridePath
            fresh.apply(fc)
            self.config = fresh
            Logger.log("CONFIG", "已重新加载 config.json: target=\"\(config.appName)\", policy=\(config.policy.mode), debounce=\(config.debounceMs)ms, fallbackPoll=\(config.fallbackPollMs)ms, dryRun=\(config.dryRun)")
            if isAuthorized && !isPaused {
                monitor.updateConfig(config, restartIfRunning: false)
                startMonitoringIfReady()
            }
            updateStatusIcon()
        }
    }

    @objc private func triggerInspectDump() {
        let cfgSnapshot = self.config
        let outURL = AppPaths.shared.inspectOutputURL
        Logger.log("INSPECT", "开始后台批量 Dump 目标应用 UI 树 -> \(outURL.path)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = buildInspectReport(config: cfgSnapshot)
            do {
                try result.report.write(to: outURL, atomically: true, encoding: .utf8)
                DispatchQueue.main.async {
                    Logger.log("INSPECT", "Dump 完成，已静默保存至: \(outURL.path)")
                    self?.stats.lastEventSummary = "已导出界面快照"
                    self?.updateStatusIcon()
                }
            } catch {
                Logger.log("ERROR", "写入 Inspect 结果失败: \(error.localizedDescription)")
            }
        }
    }

    @objc private func openConfigFile() {
        ConfigStore.ensureDefaultFile(at: config.effectiveConfigURL)
        NSWorkspace.shared.open(config.effectiveConfigURL)
    }

    private func swarmHomeDirPath() -> String {
        if let env = ProcessInfo.processInfo.environment["SWARM_MCP_HOME"], !env.isEmpty {
            return env
        }
        return (FileManager.default.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent(".swarm-mcp")
    }

    private func readPendingBoardCardCount() -> Int {
        let p = (swarmHomeDirPath() as NSString).appendingPathComponent("supervisor-cards.json")
        guard let data = FileManager.default.contents(atPath: p),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return 0
        }
        return arr.count
    }

    @objc private func openSwarmDashboard() {
        if let url = URL(string: "http://127.0.0.1:56432/") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func selectPacePreset(_ sender: NSMenuItem) {
        let presets: [(label: String, minMs: Int, maxMs: Int, rpm: Int)] = [
            ("极速档 (0.6-1.8s · 20/分)", 600, 1800, 20),
            ("均衡推荐档 (1.0-3.8s · 12/分)", 1000, 3800, 12),
            ("保守拟人档 (1.5-5.0s · 8/分)", 1500, 5000, 8),
        ]
        guard sender.tag >= 0 && sender.tag < presets.count else { return }
        let p = presets[sender.tag]
        config.humanDelayMinMs = p.minMs
        config.humanDelayMaxMs = p.maxMs
        config.policyConfig.max_clicks_per_minute = p.rpm
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        Logger.log("CONFIG", "已切换审批节奏预设: \(p.label)")
        stats.lastEventSummary = "已切换为\(p.label)"
        if isAuthorized && !isPaused {
            monitor.updateConfig(config, restartIfRunning: true)
        }
        updateStatusIcon()
    }

    @objc private func openDashboardLogFile() {
        let logPath = (swarmHomeDirPath() as NSString).appendingPathComponent("dashboard.log")
        let url = URL(fileURLWithPath: logPath)
        if !FileManager.default.fileExists(atPath: logPath) {
            try? FileManager.default.createDirectory(atPath: swarmHomeDirPath(), withIntermediateDirectories: true)
            try? "".write(to: url, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(url)
    }

    @objc private func resetMenuStats() {
        stats.pressedCount = 0
        stats.blockedCount = 0
        stats.switchedCount = 0
        stats.dryRunCount = 0
        stats.swarmResumedCount = 0
        stats.swarmWokenCount = 0
        stats.swarmRespawnedCount = 0
        stats.lastEventSummary = "已重置统计计数"
        updateStatusIcon()
    }

    @objc private func openLogFile() {
        let url = AppPaths.shared.logFileURL
        if !FileManager.default.fileExists(atPath: url.path) {
            try? "".write(to: url, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(url)
    }

    @objc private func revealProjectFolder() {
        NSWorkspace.shared.open(AppPaths.shared.projectDir)
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// ============================================================================
// MARK: - 主入口
// ============================================================================

setbuf(stdout, nil)
setbuf(stderr, nil)
AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.8)

let initialConfig = loadMergedConfig()

if initialConfig.listAppsMode {
    runListApps()
    exit(0)
}

if initialConfig.inspectMode {
    runInspectCLI(config: initialConfig)
    exit(0)
}

if initialConfig.cliMode {
    let nsApp = NSApplication.shared
    nsApp.setActivationPolicy(.prohibited)

    guard AXHelper.checkAccessibilityPermission(prompt: true) else {
        Logger.log("ERROR", "尚未获得 macOS「辅助功能」权限！请授权后重新运行。")
        exit(1)
    }

    let monitor = ProcessMonitor(config: initialConfig)
    monitor.start()

    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sigIntSource.setEventHandler {
        Logger.log("EXIT", "收到 SIGINT，正在安全释放 AXObserver 并退出...")
        monitor.stopAll()
        exit(0)
    }
    sigIntSource.resume()

    let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    sigTermSource.setEventHandler {
        Logger.log("EXIT", "收到 SIGTERM，正在安全释放 AXObserver 并退出...")
        monitor.stopAll()
        exit(0)
    }
    sigTermSource.resume()

    RunLoop.main.run()
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let controller = MenuBarController(config: initialConfig)
    app.delegate = controller
    app.run()
}
