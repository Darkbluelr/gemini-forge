import Foundation

// ============================================================================
// MARK: - 默认配置常量（实际运行优先加载同目录 config.json，支持环境变量与 CLI 参数覆盖）
// ============================================================================

let TARGET_APP_NAME: String = ProcessInfo.processInfo.environment["TARGET_APP_NAME"] ?? BrandDefaults.defaultTargetAppName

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
let DEFAULT_HUMAN_DELAY_MIN_MS: Int = 800
let DEFAULT_HUMAN_DELAY_MAX_MS: Int = 2200
let DEFAULT_ALLOW_EMPTY_CONTEXT: Bool = false
let DEFAULT_ENABLE_ENHANCED_UI: Bool = false
let DEFAULT_AUTO_SWITCH_FLAGGED: Bool = false
let DEFAULT_RETURN_TO_PREVIOUS: Bool = true
let DEFAULT_AUTO_EXPAND_SIDEBAR: Bool = true
let DEFAULT_AUTO_SELECT_FIRST_QUESTION_OPTION: Bool = true
let DEFAULT_IDLE_BEFORE_SWITCH_MS: Int = 5000
let DEFAULT_FOREGROUND_IDLE_BEFORE_SWITCH_MS: Int = -1
let DEFAULT_SIDEBAR_SWITCH_COOLDOWN_MS: Int = 5000
let DEFAULT_STALE_ALERT_MINUTES: Int = 10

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
                .appendingPathComponent(BrandDefaults.appSupportDirName, isDirectory: true)
            let userLogs = fm.urls(for: .libraryDirectory, in: .userDomainMask).first!
                .appendingPathComponent(BrandDefaults.userLogsSubpath, isDirectory: true)
            baseDir = appSupport
            logsDir = userLogs
        }

        try? fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: logsDir, withIntermediateDirectories: true)

        return AppPaths(
            projectDir: baseDir,
            configURL: baseDir.appendingPathComponent(BrandDefaults.configFileName),
            logsDir: logsDir,
            logFileURL: logsDir.appendingPathComponent(BrandDefaults.logFileName),
            inspectOutputURL: logsDir.appendingPathComponent(BrandDefaults.inspectOutputFileName)
        )
    }()
}

struct SecurityPolicyConfig: Codable {
    /// "blacklist_only"（默认全自动：拦截危险操作，其余放行）、"allowlist_tiered"（严格安全：仅放行已信任工具）或 "turbo_overnight"（过夜 Turbo：仅拦终极灾难红线，放行文件夹/应用授权与常规开发工具）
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
                "Project Bootstrap", "Checkpoint List", "Service Inspect", "Worktree Inspect",
                "Read File", "Read Multiple Files", "View File", "List Dir", "List Directory",
                "Find Files", "Find By Name", "Find Folders", "Search", "Search Code", "Search Files",
                "Grep", "Grep Search", "File Info", "Get File Info", "Command Status",
                "Git Status", "Git Diff", "Git Log", "Git Show", "Git Branch",
                "Activate Project", "Get Current Config", "Onboarding", "Initial Instructions",
                "Get Symbols Overview", "Find Symbol", "Find Referencing Symbols",
                "Find Implementations", "Find Declaration", "Get Diagnostics For File",
                "Search For Pattern", "Read Memory", "List Memories",
                "Resolve Library Id", "Query Docs", "Get Tasks", "Next Task", "Get Task",
                "Analyze Project Complexity", "Complexity Report",
                "Actcommit List Cells", "Actcommit Verify Chain", "Actcommit Fs Read", "Actcommit Fs List"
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
                "Atomic Apply And Verify", "Checkpoint Manage", "Worktree Manage", "Worktree Run Agent",
                "Write File", "Write To File", "Edit File", "Create File", "Create Directory", "Edit Block",
                "Replace File Content", "Multi Replace File Content", "Multi Edit",
                "Apply Patch", "Patch File", "Save File", "Update File", "Modify File",
                "Replace Content", "Replace In Files", "Replace Symbol Body",
                "Insert After Symbol", "Insert Before Symbol", "Rename Symbol",
                "Write Memory", "Edit Memory",
                "Move File",
                "Actcommit Fs Write", "Actcommit Fs Delete", "Actcommit Fs Rollback"
            ],
            command_exec_tools: [
                "Run Command", "Execute Command", "Start Process", "Interact With Process",
                "Bash", "Shell", "Terminal", "Run Shell Command",
                "Actcommit Shell Exec"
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
            max_clicks_per_minute: 20,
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
            maxClicksPerMinute: max(1, cfg?.max_clicks_per_minute ?? def.max_clicks_per_minute ?? 20),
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
    var foreground_idle_before_switch_ms: Int?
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
            foreground_idle_before_switch_ms: DEFAULT_FOREGROUND_IDLE_BEFORE_SWITCH_MS,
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
    var foregroundIdleBeforeSwitchMs: Int = DEFAULT_FOREGROUND_IDLE_BEFORE_SWITCH_MS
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
        if let v = fc.foreground_idle_before_switch_ms { self.foregroundIdleBeforeSwitchMs = (v < 0) ? -1 : v }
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
            foreground_idle_before_switch_ms: foregroundIdleBeforeSwitchMs,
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
      \(BrandDefaults.cliBinaryName) [选项]
      （直接双击 \(BrandDefaults.appBundleName) 将以菜单栏后台常驻模式启动）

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
// MARK: - Swarm 断点续跑配置 (config.json -> "swarm_auto_resume")
// ============================================================================

struct SwarmAutoResumeConfig: Codable {
    /// 总开关：是否在后台巡检并自动续跑中断的 Swarm Worker 会话
    var enabled: Bool?
    /// 额外指定的 .swarm 目录列表（此外会自动读取 ~/.swarm-mcp/projects.json 里的全部项目）
    var swarm_board_roots: [String]?
    /// 后台巡检间隔（秒，默认 15s）
    var scan_interval_sec: Int?
    /// 侧边栏显示已停止后等待多久才判定为真正中断（秒，默认 25s，避开正常换轮抖动）
    var stopped_grace_sec: Int?
    /// 同一任务两次自动续跑的最小冷却间隔（秒，默认 180s）
    var cooldown_per_task_sec: Int?
    /// 同一任务最多自动续跑次数（默认 3 次，防死循环烧额度）
    var max_resumes_per_task: Int?
    /// 切到后台中断会话前，要求用户在目标应用上的键鼠空闲秒数（默认 8s）
    var idle_before_resume_sec: Int?
    /// 自动发送的默认续跑文本（默认 "继续"）
    var default_reply_text: String?
    /// 新解锁 RUNNABLE 任务时，是否直接开新干净窗口接力（默认 true，彻底避免老长会话触发 POLICY_DECISION_DENY）
    var respawn_fresh_window_for_new_tasks: Bool?
    /// 单看板最大并发 Worker 数（默认 4，达到上限不再开新窗）
    var max_concurrent_workers_per_board: Int?
    /// 单看板最多自动开新窗次数熔断（默认 6 次，可在菜单栏重置）
    var max_respawns_per_board: Int?
    /// 同一看板两次自动开新窗的最小冷却间隔秒数（默认 60s）
    var respawn_cooldown_sec: Int?
    /// 开新窗口前要求键鼠空闲秒数（默认 12s，防打断用户输入）
    var idle_before_respawn_sec: Int?
    /// 老会话寿命上限：最多复用干满 N 个任务（默认 2，超过即退役不再唤醒）
    var max_tasks_per_session: Int?
    /// 兼容降级开关：关闭「换新窗口」时是否允许唤醒年轻空闲老会话（默认 false）
    var wake_idle_swarm_workers: Bool?
    /// 唤醒空闲 Worker 时发送的自定义提示词（留空则自动生成不带 --task 的 swarmctl claim 唤醒词）
    var wakeup_reply_text: String?
    /// 是否巡检并清理蓝点（准备就绪）会话（含普通蓝点中断续跑 + 已完工 Swarm 蓝点体检清点，默认 true）
    var resume_blue_dot_general_chats: Bool?
    /// 是否允许后台自动分段拖动侧边栏 AXScrollBar（默认 false，优先零滚动直读 AXRows，根治左边栏乱滚）
    var auto_scroll_sidebar: Bool?
    /// 是否启用外部中转站 AI 二审判断（false 时仅使用本地确定性规则）
    var llm_enabled: Bool?
    /// OpenAI 兼容中转站 Base URL（如 https://api.example.com/v1 或完整 /chat/completions 地址）
    var llm_base_url: String?
    /// 中转站 API Key（仅存于本机 config.json）
    var llm_api_key: String?
    /// 中转站模型名（如 gemini-2.5-flash / gpt-4o-mini / deepseek-chat）
    var llm_model: String?
    /// 推理强度（OpenAI 兼容 reasoning_effort：空=不传，支持 none / minimal / low / medium / high / xhigh）
    var llm_reasoning_effort: String?
    /// 中转站请求超时秒数（默认 30s）
    var llm_timeout_sec: Int?

    static func defaultConfig() -> SwarmAutoResumeConfig {
        return SwarmAutoResumeConfig(
            enabled: BrandDefaults.defaultSwarmAutoResumeEnabled,
            swarm_board_roots: [],
            scan_interval_sec: 15,
            stopped_grace_sec: 25,
            cooldown_per_task_sec: 180,
            max_resumes_per_task: 3,
            idle_before_resume_sec: 8,
            default_reply_text: "继续",
            respawn_fresh_window_for_new_tasks: true,
            max_concurrent_workers_per_board: 4,
            max_respawns_per_board: 6,
            respawn_cooldown_sec: 60,
            idle_before_respawn_sec: 12,
            max_tasks_per_session: 2,
            wake_idle_swarm_workers: false,
            wakeup_reply_text: "",
            resume_blue_dot_general_chats: BrandDefaults.defaultResumeBlueDotGeneralChats,
            auto_scroll_sidebar: false,
            llm_enabled: false,
            llm_base_url: "",
            llm_api_key: "",
            llm_model: "",
            llm_reasoning_effort: "",
            llm_timeout_sec: 30
        )
    }

    var isEnabled: Bool { enabled ?? BrandDefaults.defaultSwarmAutoResumeEnabled }
    var isRespawnFreshWindowEnabled: Bool { respawn_fresh_window_for_new_tasks ?? true }
    var maxConcurrentWorkersPerBoard: Int { max(1, min(8, max_concurrent_workers_per_board ?? 4)) }
    var maxRespawnsPerBoard: Int { max(1, min(20, max_respawns_per_board ?? 6)) }
    var respawnCooldownSec: TimeInterval { TimeInterval(max(20, respawn_cooldown_sec ?? 60)) }
    var idleBeforeRespawnSec: TimeInterval { TimeInterval(max(0, idle_before_respawn_sec ?? 12)) }
    var maxTasksPerSession: Int { max(1, min(6, max_tasks_per_session ?? 2)) }
    var isWakeIdleSwarmWorkersEnabled: Bool { wake_idle_swarm_workers ?? false }
    var isBlueDotGeneralChatsEnabled: Bool { resume_blue_dot_general_chats ?? BrandDefaults.defaultResumeBlueDotGeneralChats }
    var isAutoScrollSidebarEnabled: Bool { auto_scroll_sidebar ?? false }
    var customWakeupReplyText: String {
        (wakeup_reply_text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var scanIntervalSec: TimeInterval { TimeInterval(max(5, scan_interval_sec ?? 15)) }
    var stoppedGraceSec: TimeInterval { TimeInterval(max(5, stopped_grace_sec ?? 25)) }
    var cooldownPerTaskSec: TimeInterval { TimeInterval(max(30, cooldown_per_task_sec ?? 180)) }
    var maxResumesPerTask: Int { max(1, min(10, max_resumes_per_task ?? 3)) }
    var idleBeforeResumeSec: TimeInterval { TimeInterval(max(0, idle_before_resume_sec ?? 8)) }
    var replyText: String {
        let trimmed = (default_reply_text ?? "继续").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "继续" : String(trimmed.prefix(80))
    }
    var isLLMEnabled: Bool { llm_enabled ?? false }
    var llmBaseURL: String { (llm_base_url ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    var llmApiKey: String { (llm_api_key ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    var llmModel: String { (llm_model ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    var llmReasoningEffort: String {
        let norm = (llm_reasoning_effort ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowed: Set<String> = ["none", "minimal", "low", "medium", "high", "xhigh"]
        return allowed.contains(norm) ? norm : ""
    }
    var llmTimeoutSec: TimeInterval { TimeInterval(max(5, min(90, llm_timeout_sec ?? 30))) }

    var isLLMConfigured: Bool {
        !llmBaseURL.isEmpty && !llmApiKey.isEmpty && !llmModel.isEmpty
    }

    var resolvedChatCompletionsURL: URL? {
        var raw = llmBaseURL
        while raw.hasSuffix("/") { raw.removeLast() }
        guard !raw.isEmpty else { return nil }
        if !raw.hasPrefix("http://") && !raw.hasPrefix("https://") {
            raw = "https://\(raw)"
        }
        let low = raw.lowercased()
        if low.hasSuffix("/chat/completions") {
            return URL(string: raw)
        }
        if low.hasSuffix("/v1") || low.hasSuffix("/v1beta/openai") {
            return URL(string: "\(raw)/chat/completions")
        }
        return URL(string: "\(raw)/v1/chat/completions")
    }
}
