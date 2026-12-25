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
/// L3a-1：命令类灾难红线关键词（极简核心集：只拦磁盘擦除、Git 强推/强清、真正私钥与反弹壳；不再误伤日常 rm -f、局部 rm -rf、.ssh/config、.env、curl/wget、普通代码词）
let DANGEROUS_COMMAND_KEYWORDS: [String] = [
    // 1. 毁灭性磁盘擦除（毁灭性 rm -rf / ~ /Users /Volumes 等由下方目标正则精确匹配）
    "mkfs", "dd if=", "diskutil erase",

    // 2. Git 不可逆强推与清空工作区
    "push --force", "push -f", "reset --hard",
    "clean -fd", "clean -fdx", "checkout -- .",

    // 3. 真正的 SSH 私钥与授权密钥文件（不拦 .ssh/config* 与 SSH_CFG 变量）
    "id_rsa", "id_ed25519", "authorized_keys",

    // 4. 远程反弹壳（| sh / | bash 管道执行由下方正则匹配；普通 curl/wget 放行）
    "nc -e"
]

/// L3a-2：UI/系统权限/个人应用/资金/账号类高危提示关键词（覆盖整张卡片含自然语言说明行，严防非命令弹窗伪装或误点）
let DANGEROUS_UI_PROMPT_KEYWORDS: [String] = [
    // 1. Gemini App 关联的个人应用（防误点外发/删数据，精准匹配避免误伤代码里的普通变量名如 Swarm Messages）
    "gmail", "send_email", "send email", "发送邮件",
    "google calendar", "apple calendar", "delete_event", "create_event", "删除日程",
    "apple messages", "send message", "send_message", "messages app",
    "apple contacts", "google contacts", "删除联系人",
    "永久删除", "delete all",

    // 2. 不可逆销毁 / 资金动作 / 权限动作 / 生产发布动作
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
    "立即支付", "确认支付", "确认付款", "立即付款", "确认转账", "发起转账", "确认扣款", "确认扣费", "立即购买",
    "pay now", "confirm payment", "confirm purchase", "complete purchase", "confirm checkout", "proceed to checkout", "wire transfer", "transfer funds",
    "管理员密码", "输入密码", "授予管理员", "完全磁盘访问", "辅助功能权限",
    "钥匙串", "导出私钥", "上传私钥", "发送私钥", "助记词", "root 权限", "禁用 sip",
    "administrator password", "enter password", "sudo password", "full disk access",
    "seed phrase", "export private key", "grant admin", "root access", "disable sip",
    "发布到生产", "部署到生产", "连接生产数据库", "删线上", "清空线上", "强制推送",
    "deploy to prod", "deploy to production", "production database", "force push",

    // 3. Gemini 高危确认卡硬拦截（防止自动点击器替用户点破 Gemini 自身的安全/目录围栏）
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

/// L3a-Turbo：过夜 Turbo 模式终极红线关键词（仅拦截资金支付、全盘权限、密码/钥匙串、磁盘擦除与退出/切换账号）
let TURBO_OVERNIGHT_HARD_KEYWORDS: [String] = [
    "all files and folders on this mac", "files anywhere on your mac",
    "要允许 gemini 使用此 mac 上的所有文件和文件夹", "在 mac 上的任何位置读取、创建、修改、移动和删除文件",
    "important system folder", "重要系统文件夹",
    "full disk access", "完全磁盘访问", "disable sip", "禁用 sip",
    "administrator password", "enter password", "sudo password", "管理员密码", "输入密码",
    "钥匙串", "导出私钥", "上传私钥", "发送私钥", "助记词", "seed phrase", "export private key",
    "立即支付", "确认支付", "确认付款", "立即付款", "确认转账", "发起转账", "确认扣款", "确认扣费", "立即购买",
    "pay now", "confirm payment", "confirm purchase", "complete purchase", "confirm checkout", "proceed to checkout", "wire transfer", "transfer funds", "buy automatically", "自动购买",
    "quit gemini", "要退出 gemini", "are you sure you want to log out", "are you sure you want to switch accounts",
    "确定要退出吗？此操作会重启应用", "确定要切换账号吗？此操作会重启应用",
    "wipe disk", "format disk", "erase disk", "factory reset",
    "格式化磁盘", "格式化硬盘", "格式化分区", "重置为出厂", "清空废纸篓"
]

/// 过夜 Turbo 模式下仍严格拦截的外发/个人隐私工具（不拦截常规本地开发工具）
let TURBO_ALWAYS_BLOCK_TOOLS: Set<String> = [
    "gmail", "send email", "delete email", "mail", "apple mail", "control mail",
    "delete event", "messages", "apple messages", "control messages", "send message"
]

let DANGEROUS_KEYWORDS: [String] = DANGEROUS_COMMAND_KEYWORDS + DANGEROUS_UI_PROMPT_KEYWORDS

/// L3b：灾难级命令正则（只拦真正不可逆的大范围破坏、删机、清仓与凭据窃取，放行日常开发局部操作）
let DANGEROUS_REGEX_PATTERNS: [(name: String, pattern: String)] = [
    ("catastrophic rm recursive delete", #"(?i)\brm\s+(?:[^\n;|&<>]*\s)?(?:-[a-z]*r[a-z]*\b|--recursive\b)[^\n;|&<>]*?(?:\s+|--\s+)["']?(?:/\*?|~(?:/\*?)?|\$\{?HOME\}?(?:/\*?)?|/(?:Users|Volumes)(?:/[^/\s"'`;|&]+)?(?:/\*?)?|/Volumes/[^/\s"'`;|&]+/Projects(?:/[^/\s"'`;|&]+)?(?:/\*?)?|/Users/[^/\s"'`;|&]+/(?:Desktop|Documents|Downloads|Projects(?:/[^/\s"'`;|&]+)?)(?:/\*?)?|/(?:System|Applications|Library|etc|usr|bin|sbin|var|opt)(?:/\*?)?|(?:[^\s"'`;|&]*/)?\.git(?:/\*?)?|\.\.(?:/[^\s"'`;|&]*)?|\.(?:/\*?)?|\*)["']?(?:\s|$|[;|&')])"#),
    ("find/xargs/rsync destructive delete", #"(?i)\b(?:find\b[^\n;|&]*\s(?:-delete|-exec\s+(?:/bin/)?rm\b)|xargs\b[^\n;|&]*\brm\s+[^\n;|&]*-[a-z]*r|rsync\b[^\n;|&]*\s--delete\b)"#),
    ("catastrophic script recursive delete", #"(?i)(?:\b(?:shutil\.rmtree|rmsync|fs\.promises\.rm|fs\.rm)|\.\s*(?:promises\.)?rm(?:sync)?)\s*\(\s*(?:[^)\n]*\b(?:expanduser|homedir|home)\b|["'](?:/\*?|~(?:/\*?)?|/(?:Users|Volumes)(?:/[^/\s"'`]+)?(?:/\*?)?|/Volumes/[^/\s"'`]+/Projects(?:/[^/\s"'`]+)?(?:/\*?)?|/Users/[^/\s"'`]+/(?:Desktop|Documents|Downloads|Projects(?:/[^/\s"'`]+)?)(?:/\*?)?|/(?:System|Applications|Library|etc|usr|bin|sbin|var|opt)(?:/\*?)?|(?:[^"'`]*/)?\.git(?:/\*?)?|\.\.(?:/[^"'`]*)?|\.(?:/\*?)?)["'])"#),
    ("sudo/su privilege escalation", #"(?i)(?:^|[^a-z0-9_])(sudo|su)\s+"#),
    ("disk/filesystem/backup wipe", #"(?i)\b(?:mkfs|diskutil\s+(?:erase\w*|zerodisk|randomdisk|secureerase|partitiondisk|apfs\s+delete\w*|corestorage\s+delete\w*)|dd\b[^\n;|&]*\b(?:if=|of=/dev/)|fdisk|newfs|csrutil|nvram|spctl\s+--master-disable|tmutil\s+delete\w*|asr\s+restore)\b"#),
    ("root dangerous permission change", #"(?i)\b(?:chmod\s+(?:-[a-z]*r[a-z]*\s+)?(?:777|000)|chown\s+-[a-z]*r)\b[^\n;|&]*\s+/(?:\s|$|[;|&]|(?:etc|system|library|users|volumes|usr|bin|sbin)\b)"#),
    ("remote script execution", #"(?i)(?:\|\s*(?:/(?:usr/)?bin/)?(?:ba|z|da|k|c)?sh\b|(?:ba|z|da|k|c)?sh\s+<\s*\(\s*(?:curl|wget)\b|(?:curl|wget)\b[^\n;|&]*\|\s*(?:/(?:usr/)?bin/)?(?:python3?|perl|ruby|node)\s*(?:$|-(?:\s|$|[;|&])|[;|&])|\beval\s+["']?\$\(\s*(?:curl|wget)\b)"#),
    ("destructive git command", #"(?i)\bgit(?:\s+(?:-[Cc]\s+\S+|--(?:git-dir|work-tree|namespace)(?:=|\s+)\S+|--no-pager))*\s+(reset\s+--hard|push\b|clean\s+-[a-z]*f|checkout\s+--\s+\.)"#),
    ("external publish / infra destroy", #"(?i)\b((npm|pnpm|yarn|cargo)\s+publish|twine\s+upload|docker\s+push|kubectl\s+delete|terraform\s+destroy)\b"#),
    ("destructive database/redis wipe", #"(?i)\b(drop\s+(?:database|schema)|flushall|flushdb)\b"#),
    ("system power / launchctl unload", #"(?i)\b(shutdown|reboot|halt|launchctl\s+(unload|bootout))\b"#),
    ("overwrite device node", #"(?i)>\s*/dev/(sd|disk|rdisk|nvme)"#),
    ("modify system directory", #"(?i)(?:>>?\s*|\b(?:rm|mv|cp|tee|chmod|chown|install|ln)\b[^;\n|&]*\s+)(?:/etc/|/system/|/library/)"#),
    ("macos keychain security cli", #"(?i)(?:^|[\s;|&`(])(?:/usr/bin/)?security\s+(?:dump-keychain|find-(?:generic|internet)-password|add-(?:generic|internet)-password|delete-(?:generic|internet)-password|unlock-keychain|lock-keychain|set-keychain-password|export\b|import\b)"#)
]

/// 始终禁止触碰的真正私钥、系统凭据与个人隐私目录（豁免 .ssh/config* 与项目内 .env，彻底告别日常误拦）
let FORBIDDEN_PATH_FRAGMENTS: [String] = [
    "/.ssh/id_rsa", "/.ssh/id_ed25519", "/.ssh/id_ecdsa", "/.ssh/id_dsa", "/.ssh/authorized_keys",
    "/id_rsa", "/id_ed25519",
    "/.aws/credentials", "/.gnupg", "/.netrc",
    "/library/keychains", "/library/launchagents", "/library/launchdaemons",
    "/library/messages", "/library/mail", "/library/cookies", "/library/safari",
    "/.git/hooks",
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
    "AXColumn",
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

    /// 结构化拆分 Gemini 原生「Run Command / 运行命令」卡片（区分前置横幅、自然语言说明、真实可执行命令与底部免责声明）
    struct ParsedNativeRunCommandCard {
        let bannerLines: [String]
        let proseLines: [String]
        let commandText: String
        let metaLines: [String]
        let footerLines: [String]
    }

    static func parseNativeRunCommandCard(from rawText: String) -> ParsedNativeRunCommandCard? {
        let lines = rawText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard let headerIdx = lines.firstIndex(where: {
            $0.caseInsensitiveCompare("Run Command") == .orderedSame || $0 == "运行命令"
        }) else {
            return nil
        }

        // 要求 header 之后存在显式的 "Command" / "命令" 分隔标签，结构不明确时返回 nil（Fail-Closed 回退全量扫描）
        guard let cmdLabelOffset = lines[(headerIdx + 1)...].firstIndex(where: {
            $0.caseInsensitiveCompare("Command") == .orderedSame || $0 == "命令"
        }) else {
            return nil
        }

        let bannerLines = Array(lines[0..<headerIdx])
        let proseLines = Array(lines[(headerIdx + 1)..<cmdLabelOffset])
        var bodyLines = Array(lines[(cmdLabelOffset + 1)...])
        guard !bodyLines.isEmpty else { return nil }

        // 仅从尾部反向剥离 Gemini 固定免责声明与工作目录元信息，绝不误删命令中间行
        var footerLines: [String] = []
        var metaLines: [String] = []
        while let last = bodyLines.last {
            let normLast = SecurityPolicy.normalizeQuotes(last)
            let low = normLast.lowercased()
            if SafetyGuard.isCommandCardDisclaimerLine(normLast) ||
               low == "review risks" || normLast == "查看相关风险" || normLast == "了解相关风险" ||
               low == "show details" || low == "hide details" {
                footerLines.insert(last, at: 0)
                bodyLines.removeLast()
            } else if low.hasPrefix("working directory") || low.hasPrefix("cwd") || normLast.hasPrefix("工作目录") ||
                      (low.hasPrefix("in ") && normLast.contains("/")) {
                metaLines.insert(last, at: 0)
                bodyLines.removeLast()
            } else {
                break
            }
        }

        let cleanedCmdLines: [String] = bodyLines.compactMap { line in
            var cleaned = line
            if cleaned.hasPrefix("$ ") {
                cleaned = String(cleaned.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            return cleaned.isEmpty ? nil : cleaned
        }
        guard !cleanedCmdLines.isEmpty else { return nil }

        return ParsedNativeRunCommandCard(
            bannerLines: bannerLines,
            proseLines: proseLines,
            commandText: cleanedCmdLines.joined(separator: "\n"),
            metaLines: metaLines,
            footerLines: footerLines
        )
    }

    /// 从命令执行类卡片的 Details 中提取命令文本（支持 MCP `command:` 键值与 Gemini 原生 Run Command / 运行命令 卡片）
    static func extractCommandPayload(from details: String) -> String? {
        if let parsed = parseNativeRunCommandCard(from: details) {
            return parsed.commandText
        }

        let normalized = SecurityPolicy.normalizeQuotes(details)
        let patterns = [
            #"(?i)(?:\b(?:command|cmd|command_line|commandline)|命令)["']?\s*[:=：]\s*"([^"\n]+)""#,
            #"(?i)(?:\b(?:command|cmd|command_line|commandline)|命令)["']?\s*[:=：]\s*([^\n|;,}]+)"#
        ]
        let nsRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        for p in patterns {
            guard let rx = try? NSRegularExpression(pattern: p, options: []),
                  let m = rx.firstMatch(in: normalized, options: [], range: nsRange),
                  m.numberOfRanges >= 2,
                  let r = Range(m.range(at: 1), in: normalized) else { continue }
            let cmd = String(normalized[r]).trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n\"';,"))
            if !cmd.isEmpty {
                let extraArgs = extractSplitArgs(from: normalized)
                if !extraArgs.isEmpty {
                    return "\(cmd) \(extraArgs.joined(separator: " "))"
                }
                return cmd
            }
        }

        // Gemini 原生内嵌「Run Command / 运行命令」卡片兜底（无显式 Command / 命令 标签时）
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

    /// 解析 MCP 拆分式 `args: ["-rf", "/"]` 或 ObjC `Args: ("-rf", "/")` 参数数组，防止通过拆分 command 与 args 绕过高危命令检测
    static func extractSplitArgs(from normalizedDetails: String) -> [String] {
        let keyPattern = #"(?i)\b(?:args|argv)["']?\s*[:=：]\s*"#
        guard let keyRx = try? NSRegularExpression(pattern: keyPattern, options: []) else { return [] }
        let fullRange = NSRange(normalizedDetails.startIndex..<normalizedDetails.endIndex, in: normalizedDetails)
        guard let m = keyRx.firstMatch(in: normalizedDetails, options: [], range: fullRange),
              let matchRange = Range(m.range, in: normalizedDetails) else { return [] }

        let openIdx = matchRange.upperBound
        guard openIdx < normalizedDetails.endIndex else { return [] }
        let openCh = normalizedDetails[openIdx]
        guard openCh == "(" || openCh == "[" else { return [] }
        let closeCh: Character = (openCh == "(") ? ")" : "]"

        // 括号配对 + 引号感知扫描，防止参数内部包含 `()` / `[]`（如 `bash <(curl ...)`）提前截断
        var depth = 0
        var inQuote: Character? = nil
        var escaped = false
        var scan = openIdx
        var closeIdx: String.Index? = nil
        while scan < normalizedDetails.endIndex {
            let ch = normalizedDetails[scan]
            if let q = inQuote {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == q {
                    inQuote = nil
                }
            } else {
                if ch == "\"" || ch == "'" {
                    inQuote = ch
                } else if ch == openCh {
                    depth += 1
                } else if ch == closeCh {
                    depth -= 1
                    if depth == 0 {
                        closeIdx = scan
                        break
                    }
                }
            }
            scan = normalizedDetails.index(after: scan)
        }
        guard let endBracket = closeIdx else { return [] }
        let bodyStart = normalizedDetails.index(after: openIdx)
        let body = String(normalizedDetails[bodyStart..<endBracket]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return [] }

        // 支持引号包裹项（含内部空格与括号）与未加引号逗号/换行分隔项（先跳过前导空白，避免未引号分支吞掉带引号参数）
        let itemPattern = #"\s*(?:"((?:[^"\\]|\\.)*)"|'((?:[^'\\]|\\.)*)'|([^,\n\r"']+))"#
        guard let itemRx = try? NSRegularExpression(pattern: itemPattern, options: []) else { return [] }
        let bodyNSRange = NSRange(body.startIndex..<body.endIndex, in: body)
        var items: [String] = []
        for im in itemRx.matches(in: body, options: [], range: bodyNSRange) {
            for g in 1...3 {
                let r = im.range(at: g)
                if r.location != NSNotFound, let sr = Range(r, in: body) {
                    let token = String(body[sr]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !token.isEmpty {
                        items.append(token)
                    }
                    break
                }
            }
        }
        return items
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
    private let uiPromptDangerousKeywords: [String]
    private let config: Config
    private let policy: SecurityPolicy

    init(config: Config) {
        self.config = config
        self.policy = config.policy
        self.allDangerousKeywords = DANGEROUS_KEYWORDS + config.extraDangerousKeywords
        self.uiPromptDangerousKeywords = DANGEROUS_UI_PROMPT_KEYWORDS + config.extraDangerousKeywords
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

    static func isGeminiBundle(_ bundleIdentifier: String?) -> Bool {
        let bid = (bundleIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return bid == "com.google.geminimacos" || bid == "com.custom.gemini.second" || bid.hasPrefix("com.custom.gemini.")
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
        context: ParentContext,
        conversationId: String? = nil,
        conversationTitle: String = ""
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

        if Self.isGeminiBundle(app.bundleIdentifier) {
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

        return evaluateCardContext(context, conversationId: conversationId, conversationTitle: conversationTitle)
    }

    /// 卡片内容与分级策略核心评估入口（与 AXUIElement 解耦，便于直接做确定性安全单测）
    func evaluateCardContext(
        _ context: ParentContext,
        conversationId: String? = nil,
        conversationTitle: String = ""
    ) -> SafetyDecision {
        let modeLower = policy.mode.lowercased()
        let isStrictAllowlistMode = (modeLower == "allowlist_tiered")
        let isTurboOvernightMode = (modeLower == "turbo_overnight")

        // L3d（前置）：明确的危险工具黑名单（过夜 Turbo 模式仅拦外发邮件/短信/删日程等个人隐私工具，常规开发工具走下方灾难红线）
        if let rawToolName = context.toolName {
            let toolKey = SecurityPolicy.normalizeToolKey(rawToolName)
            let blockedTools = isTurboOvernightMode ? TURBO_ALWAYS_BLOCK_TOOLS : policy.alwaysBlockTools
            if blockedTools.contains(toolKey) {
                return SafetyDecision(allowed: false, reason: "「\(rawToolName)」属于高危或隐私工具，已拦截", tier: "Tier3-Blocked")
            }
        }

        let osascriptPattern = #"(?i)(?:^|[\s;|&`(])(?:/usr/bin/)?osascript\b"#

        // 语义隔离：区分「代码编辑/只读工具」、「命令执行工具」与「未知工具/系统提示卡」
        // 避免把代码 diff 正文、kbatch 补丁 JSON 或自然语言任务说明误判成正在执行的危险命令！
        let parsedToolKey = context.toolName.map { SecurityPolicy.normalizeToolKey($0) }
        let isCommandExecTool: Bool = {
            guard let k = parsedToolKey else { return false }
            return policy.commandExecTools.contains(k)
        }()
        let isCodeEditTool: Bool = {
            guard let raw = context.toolName, let k = parsedToolKey else { return false }
            if isCommandExecTool { return false }
            if policy.workspaceWriteTools.contains(k) { return true }
            if policy.autoAllowTools.contains(k) { return false }
            return SafetyGuard.looksLikeWriteTool(raw)
        }()
        let isReadOnlyTool: Bool = {
            guard let raw = context.toolName, let k = parsedToolKey else { return false }
            if isCodeEditTool || isCommandExecTool { return false }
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
                    if let badPath = findSensitivePathViolation(in: cmdField) {
                        return SafetyDecision(allowed: false, reason: "校验命令涉及敏感路径 [\(badPath)]", tier: "L3-SensitivePath")
                    }
                    if isStrictAllowlistMode {
                        let inlineScriptPattern = #"(?i)\b(python3?|node|perl|ruby|php|bash|zsh|sh|osascript)\s+-[a-z]*[ce]\b"#
                        if cmdField.range(of: inlineScriptPattern, options: .regularExpression) != nil {
                            return SafetyDecision(allowed: false, reason: "校验命令包含内联脚本参数 (-c/-e)", tier: "L3-InlineScript")
                        }
                    } else if cmdField.range(of: osascriptPattern, options: .regularExpression) != nil {
                        return SafetyDecision(allowed: false, reason: "校验命令包含 osascript 系统自动化调用", tier: "L3-InlineScript")
                    }
                }
            }
        } else if isCommandExecTool {
            // L3f 前置：非 Turbo 模式下，命令行执行卡片严禁折叠/截断状态下放行（Fail-Closed）
            if !isTurboOvernightMode && policy.blockTruncatedForRiskyTools && context.appearsTruncated {
                return SafetyDecision(allowed: false, reason: "命令内容被折叠或截断，无法检查安全性", tier: "L3-HiddenCommand")
            }

            if let nativeCard = TextAnalyzer.parseNativeRunCommandCard(from: context.rawCardText) {
                // 1) 卡片头之前的横幅文案做危险扫描（防系统弹窗伪装 Run Command）
                if !nativeCard.bannerLines.isEmpty {
                    let bannerDecoded = TextAnalyzer.decodeUnicodeEscapes(nativeCard.bannerLines.joined(separator: "\n"))
                    let bannerHit = isTurboOvernightMode ? matchTurboHardDanger(in: bannerDecoded) : matchDanger(in: bannerDecoded)
                    if let hit = bannerHit {
                        return SafetyDecision(allowed: false, reason: "命中高危操作规则 [\(hit)]", tier: "L3-CardDanger")
                    }
                    if let badPath = findSensitivePathViolation(in: bannerDecoded) {
                        return SafetyDecision(allowed: false, reason: "涉及敏感系统或密钥路径 [\(badPath)]", tier: "L3-SensitivePath")
                    }
                }

                // 2) 自然语言任务说明行仅检查 UI/权限/隐私/资金/账号类高危提示，不误伤描述中的 shell/代码术语（如 keychain/.env/rm -rf）
                if !isTurboOvernightMode && !nativeCard.proseLines.isEmpty {
                    let proseDecoded = TextAnalyzer.decodeUnicodeEscapes(nativeCard.proseLines.joined(separator: "\n"))
                    if let hit = matchUiPromptDanger(in: proseDecoded, excludingKeywords: SafetyGuard.commandCardDisclaimerKeywords) {
                        return SafetyDecision(allowed: false, reason: "命中高危操作规则 [\(hit)]", tier: "L3-CardDanger")
                    }
                }

                // 3) 卡片元信息行（如工作目录 Working directory / cwd）检查敏感路径
                if !nativeCard.metaLines.isEmpty {
                    let metaDecoded = TextAnalyzer.decodeUnicodeEscapes(nativeCard.metaLines.joined(separator: "\n"))
                    if let badPath = findSensitivePathViolation(in: metaDecoded) {
                        return SafetyDecision(allowed: false, reason: "涉及敏感系统或密钥路径 [\(badPath)]", tier: "L3-SensitivePath")
                    }
                    if let relViolation = validateRelativePaths(in: metaDecoded) {
                        return SafetyDecision(allowed: false, reason: relViolation, tier: "L3-PathTraversal")
                    }
                }

                // 4) 真实可执行命令区：先对结构验证通过的 kbatch patch JSON heredoc 与只读审查代理（codex-run/agy-run/cat>/tmp）的 heredoc 提示词做语义隔离
                let kbatchIso = SafetyGuard.isolateKbatchPatchPayloads(in: nativeCard.commandText)
                if let violation = kbatchIso.pathViolation {
                    return SafetyDecision(allowed: false, reason: violation.reason, tier: violation.tier)
                }
                let isolatedRawCmd = SafetyGuard.isolateAgentPromptHeredocs(in: kbatchIso.sanitizedRawCommand)
                let decodedShellCmd = TextAnalyzer.decodeUnicodeEscapes(isolatedRawCmd)

                // 同时扫描原始命令与反转义后命令，既防 \rm -rf / 被 \r 吃掉，也防 \u0072m -rf / 编码绕过
                let cmdDangerHit: String? = isTurboOvernightMode
                    ? (matchTurboCommandDanger(in: isolatedRawCmd) ?? matchTurboCommandDanger(in: decodedShellCmd))
                    : (matchDanger(in: isolatedRawCmd, allowNegatedPromptPhrases: true) ?? matchDanger(in: decodedShellCmd, allowNegatedPromptPhrases: true))
                if let hit = cmdDangerHit {
                    return SafetyDecision(allowed: false, reason: "命中高危操作规则 [\(hit)]", tier: "L3-CardDanger")
                }
                if let badPath = findSensitivePathViolation(in: isolatedRawCmd) ?? findSensitivePathViolation(in: decodedShellCmd) {
                    return SafetyDecision(allowed: false, reason: "涉及敏感系统或密钥路径 [\(badPath)]", tier: "L3-SensitivePath")
                }
                if let relViolation = validateRelativePaths(in: decodedShellCmd) {
                    return SafetyDecision(allowed: false, reason: relViolation, tier: "L3-PathTraversal")
                }
                if !isTurboOvernightMode && decodedShellCmd.range(of: osascriptPattern, options: .regularExpression) != nil {
                    return SafetyDecision(allowed: false, reason: "包含 osascript 系统自动化命令，需人工确认", tier: "L3-InlineScript")
                }
            } else {
                // 非原生卡片（如 MCP Execute Command / Bash）或缺少显式 Command 标签：保持 Fail-Closed，仅对可验证的 kbatch / 审查代理 heredoc 做隔离
                let kbatchIso = SafetyGuard.isolateKbatchPatchPayloads(in: context.rawCardText)
                if let violation = kbatchIso.pathViolation {
                    return SafetyDecision(allowed: false, reason: violation.reason, tier: violation.tier)
                }
                let isolatedRawCmd = SafetyGuard.isolateAgentPromptHeredocs(in: kbatchIso.sanitizedRawCommand)
                let decodedForScan = TextAnalyzer.decodeUnicodeEscapes(isolatedRawCmd)

                let cardDangerHit: String? = isTurboOvernightMode
                    ? matchTurboCommandDanger(in: decodedForScan)
                    : evaluateCardDanger(cardText: decodedForScan, toolName: context.toolName, appearsTruncated: context.appearsTruncated)
                if let hit = cardDangerHit {
                    return SafetyDecision(allowed: false, reason: "命中高危操作规则 [\(hit)]", tier: "L3-CardDanger")
                }
                if let badPath = findSensitivePathViolation(in: decodedForScan) {
                    return SafetyDecision(allowed: false, reason: "涉及敏感系统或密钥路径 [\(badPath)]", tier: "L3-SensitivePath")
                }
                if let relViolation = validateRelativePaths(in: decodedForScan) {
                    return SafetyDecision(allowed: false, reason: relViolation, tier: "L3-PathTraversal")
                }
                if let cmd = TextAnalyzer.extractCommandPayload(from: decodedForScan) {
                    let hit = isTurboOvernightMode ? matchTurboCommandDanger(in: cmd) : matchDanger(in: cmd)
                    if let hit = hit {
                        return SafetyDecision(allowed: false, reason: "命中高危操作规则 [\(hit)]", tier: "L3-CardDanger")
                    }
                    if let badPath = findSensitivePathViolation(in: cmd) {
                        return SafetyDecision(allowed: false, reason: "涉及敏感系统或密钥路径 [\(badPath)]", tier: "L3-SensitivePath")
                    }
                    if !isTurboOvernightMode && cmd.range(of: osascriptPattern, options: .regularExpression) != nil {
                        return SafetyDecision(allowed: false, reason: "包含 osascript 系统自动化命令，需人工确认", tier: "L3-InlineScript")
                    }
                }
            }
        } else {
            // 未知工具 / Gemini 系统提示卡：Turbo 过夜模式仅拦截终极灾难红线（全盘权限/支付/退出/删库/敏感系统目录），放行普通项目文件夹与 python/工具授权卡
            if isTurboOvernightMode {
                if let hit = matchTurboHardDanger(in: context.decodedCardText) {
                    return SafetyDecision(allowed: false, reason: "过夜 Turbo 终极红线拦截 [\(hit)]", tier: "L3-CardDanger")
                }
                if let badPath = findSensitivePathViolation(in: context.decodedCardText) {
                    return SafetyDecision(allowed: false, reason: "涉及敏感系统或密钥路径 [\(badPath)]", tier: "L3-SensitivePath")
                }
                for p in TextAnalyzer.extractFilesystemPaths(from: context.decodedCardText) {
                    let norm = SecurityPolicy.expandAndNormalizePath(p).lowercased()
                    if FORBIDDEN_WRITE_SYSTEM_PREFIXES.contains(where: { norm.hasPrefix($0) || norm.hasPrefix("/private" + $0) }) {
                        return SafetyDecision(allowed: false, reason: "禁止授权系统核心目录 [\(p)]", tier: "L3-SensitivePath")
                    }
                }
            } else {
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
            }
            if let relViolation = validateRelativePaths(in: context.decodedCardText) {
                return SafetyDecision(allowed: false, reason: relViolation, tier: "L3-PathTraversal")
            }
        }

        // L3c：Swarm Worktree / 任务归属防双窗踩踏门禁（即便是 TurboOvernight 模式也严禁放行非持有者操作他人 worktree）
        if let conflict = SwarmWorktreeOwnershipGuard.checkConflict(
            cardText: context.decodedCardText,
            conversationId: conversationId,
            conversationTitle: conversationTitle
        ) {
            return SafetyDecision(
                allowed: false,
                reason: conflict.reason,
                tier: "L3-SwarmOwnershipConflict"
            )
        }

        // 可选全局上下文关键词白名单
        if !config.requiredContextKeywords.isEmpty {
            let lowerCtx = context.decodedCardText.lowercased()
            let hitWhitelist = config.requiredContextKeywords.contains { lowerCtx.contains($0.lowercased()) }
            if !hitWhitelist {
                return SafetyDecision(allowed: false, reason: "未命中必填上下文关键词 \(config.requiredContextKeywords)", tier: "L4-ContextWhitelist")
            }
        }

        if isTurboOvernightMode {
            return SafetyDecision(allowed: true, reason: "OK (过夜 Turbo 模式：未命中灾难红线，自动放行)", tier: "TurboOvernightAllow")
        }

        // 默认模式（blacklist_only）：过完以上全部高危防线即自动放行，无需每装一个新 MCP 都手动登记！
        if !isStrictAllowlistMode {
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

        return matchDanger(in: cardText, excludingKeywords: baseExclusions)
    }

    // MARK: - kbatch patch JSON Heredoc 语义隔离

    struct KbatchIsolationResult {
        let sanitizedRawCommand: String
        let patchPaths: [String]
        let isolatedBlockCount: Int
        let pathViolation: (reason: String, tier: String)?
    }

    private static let kbatchPatchItemAllowedKeys: Set<String> = [
        "path", "target", "replacement", "create", "content", "overwrite", "all", "expected_count", "edits"
    ]
    private static let kbatchPatchSubEditAllowedKeys: Set<String> = [
        "target", "replacement", "all", "expected_count"
    ]

    /// 识别并隔离 `kbatch patch <<'DELIM' <JSON> DELIM` 中的代码补丁正文（兼容 Gemini AX 将换行压成空格的格式）：
    /// - 严格执行 JSON 括号状态机 + Foundation JSONSerialization 校验 + kbatch 字段白名单校验 + 闭合定界符匹配；
    /// - 非引号定界符（<<EOF）若含 $( 或反引号则拒绝隔离（Fail-Closed，防 Shell 展开注入）；
    /// - 含 --allow-outside-cwd / -f / --file 时拒绝隔离（Fail-Closed）；
    /// - 对全部目标 "path"（以及结合前置 `cd <dir>` 解析后的路径）强制执行敏感目录/密钥与 ../ 路径穿越防线。
    static func isolateKbatchPatchPayloads(in rawCommand: String) -> KbatchIsolationResult {
        let headerPattern = #"(?:^|[\s;&|(])(?:/opt/homebrew/bin/|/usr/local/bin/)?kbatch\s+patch\b([^\n;&|<>]*?)<<-?\s*(['"“”‘’\\]?)([A-Za-z_][A-Za-z0-9_-]*)(['"“”‘’]?)"#
        guard let headerRx = try? NSRegularExpression(pattern: headerPattern, options: []) else {
            return KbatchIsolationResult(sanitizedRawCommand: rawCommand, patchPaths: [], isolatedBlockCount: 0, pathViolation: nil)
        }

        let nsText = rawCommand as NSString
        var searchLocation = 0
        var replacements: [(range: NSRange, placeholder: String)] = []
        var extractedPaths: [String] = []

        while searchLocation < nsText.length {
            let searchRange = NSRange(location: searchLocation, length: nsText.length - searchLocation)
            guard let match = headerRx.firstMatch(in: rawCommand, options: [], range: searchRange) else {
                break
            }
            let matchEnd = match.range.location + match.range.length
            searchLocation = matchEnd

            let flagsText = match.range(at: 1).location != NSNotFound
                ? nsText.substring(with: match.range(at: 1))
                : ""
            let openQuote = match.range(at: 2).location != NSNotFound
                ? nsText.substring(with: match.range(at: 2))
                : ""
            let delim = match.range(at: 3).location != NSNotFound
                ? nsText.substring(with: match.range(at: 3))
                : ""
            let closeQuote = match.range(at: 4).location != NSNotFound
                ? nsText.substring(with: match.range(at: 4))
                : ""

            guard !delim.isEmpty else { continue }
            // 严禁对越界写入或外部文件模式放宽扫描
            if flagsText.contains("--allow-outside-cwd") ||
               flagsText.range(of: #"(?:^|\s)(?:-f|--file)\b"#, options: .regularExpression) != nil {
                continue
            }
            let isQuotedDelim = (!openQuote.isEmpty && (openQuote == "\\" || !closeQuote.isEmpty))

            guard let afterHeaderIdx = Range(NSRange(location: matchEnd, length: 0), in: rawCommand)?.lowerBound else {
                continue
            }

            // 跳过 heredoc 声明后的空白，定位 JSON 起始 '[' 或 '{'
            var idx = afterHeaderIdx
            while idx < rawCommand.endIndex && (rawCommand[idx] == " " || rawCommand[idx] == "\t" || rawCommand[idx] == "\n" || rawCommand[idx] == "\r") {
                idx = rawCommand.index(after: idx)
            }
            guard idx < rawCommand.endIndex, (rawCommand[idx] == "[" || rawCommand[idx] == "{") else {
                continue
            }
            let jsonStart = idx

            // 严格 JSON 括号/字符串扫描器，寻找与 jsonStart 配对的闭合 ']' 或 '}'
            var depth = 0
            var inString = false
            var escaped = false
            var jsonEndExclusive: String.Index? = nil
            var scan = jsonStart
            while scan < rawCommand.endIndex {
                let ch = rawCommand[scan]
                if inString {
                    if escaped {
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == "\"" {
                        inString = false
                    }
                } else {
                    if ch == "\"" {
                        inString = true
                    } else if ch == "[" || ch == "{" {
                        depth += 1
                    } else if ch == "]" || ch == "}" {
                        depth -= 1
                        if depth == 0 {
                            jsonEndExclusive = rawCommand.index(after: scan)
                            break
                        }
                    }
                }
                scan = rawCommand.index(after: scan)
            }
            guard let jsonEnd = jsonEndExclusive, !inString, depth == 0 else {
                continue
            }

            // 验证紧跟在 JSON 之后的是精确匹配的闭合 heredoc 定界符（且后接空白/分隔符/末尾）
            var afterJson = jsonEnd
            while afterJson < rawCommand.endIndex && (rawCommand[afterJson] == " " || rawCommand[afterJson] == "\t" || rawCommand[afterJson] == "\n" || rawCommand[afterJson] == "\r") {
                afterJson = rawCommand.index(after: afterJson)
            }
            guard rawCommand[afterJson...].hasPrefix(delim) else {
                continue
            }
            let afterDelim = rawCommand.index(afterJson, offsetBy: delim.count)
            if afterDelim < rawCommand.endIndex {
                let nextCh = rawCommand[afterDelim]
                let validBoundary = nextCh == " " || nextCh == "\t" || nextCh == "\n" || nextCh == "\r" ||
                    nextCh == ";" || nextCh == "&" || nextCh == "|" || nextCh == ")" || nextCh == "#"
                if !validBoundary {
                    continue
                }
            }

            let jsonSlice = String(rawCommand[jsonStart..<jsonEnd])
            // 未加引号的 heredoc 若包含命令替换，拒绝隔离（Fail-Closed）
            if !isQuotedDelim && (jsonSlice.contains("$(") || jsonSlice.contains("`")) {
                continue
            }

            // 用真实 JSONSerialization 验证语法与 kbatch patch Schema 白名单
            guard let jsonData = jsonSlice.data(using: .utf8),
                  let parsedObj = try? JSONSerialization.jsonObject(with: jsonData, options: []) else {
                continue
            }

            let items: [[String: Any]]
            if let arr = parsedObj as? [[String: Any]], !arr.isEmpty {
                items = arr
            } else if let dict = parsedObj as? [String: Any],
                      dict.keys.count == 1,
                      let arr = dict["edits"] as? [[String: Any]],
                      !arr.isEmpty {
                items = arr
            } else {
                continue
            }

            var blockPaths: [String] = []
            var schemaValid = true
            for item in items {
                guard let pathStr = item["path"] as? String,
                      !pathStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    schemaValid = false
                    break
                }
                for k in item.keys {
                    if !kbatchPatchItemAllowedKeys.contains(k) {
                        schemaValid = false
                        break
                    }
                }
                if !schemaValid { break }
                if let subEdits = item["edits"] {
                    guard let subArr = subEdits as? [[String: Any]], !subArr.isEmpty else {
                        schemaValid = false
                        break
                    }
                    for h in subArr {
                        for hk in h.keys where !kbatchPatchSubEditAllowedKeys.contains(hk) {
                            schemaValid = false
                            break
                        }
                        if !schemaValid { break }
                    }
                }
                if !schemaValid { break }
                blockPaths.append(pathStr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            guard schemaValid else { continue }

            extractedPaths.append(contentsOf: blockPaths)
            let replaceRange = NSRange(jsonStart..<jsonEnd, in: rawCommand)
            replacements.append((range: replaceRange, placeholder: "[kbatch_patch_payload]"))
            // 以 UTF-16 偏移推进 searchLocation，确保包含中文字符时不会错位
            searchLocation = NSRange(rawCommand.startIndex..<afterDelim, in: rawCommand).length
        }

        guard !replacements.isEmpty else {
            return KbatchIsolationResult(sanitizedRawCommand: rawCommand, patchPaths: [], isolatedBlockCount: 0, pathViolation: nil)
        }

        let mutable = NSMutableString(string: rawCommand)
        for rep in replacements.reversed() {
            mutable.replaceCharacters(in: rep.range, with: rep.placeholder)
        }
        let sanitized = mutable as String

        // 提取外层命令中的 `cd <dir>`，用于与相对路径拼接后复查系统写目录与敏感路径（防 `cd /etc && kbatch patch` 写 `hosts`）
        let cdDirs = extractCdDirectories(from: sanitized)
        let violation = validateKbatchPatchPaths(extractedPaths, cdDirectories: cdDirs)

        return KbatchIsolationResult(
            sanitizedRawCommand: sanitized,
            patchPaths: extractedPaths,
            isolatedBlockCount: replacements.count,
            pathViolation: violation
        )
    }

    private static func extractCdDirectories(from shellText: String) -> [String] {
        let pattern = #"(?:^|[\s;&|(])cd\s+(?:"([^"\n]+)"|'([^'\n]+)'|([^\s"'`;|&<>]+))"#
        guard let rx = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let nsRange = NSRange(shellText.startIndex..<shellText.endIndex, in: shellText)
        var dirs: [String] = []
        for m in rx.matches(in: shellText, options: [], range: nsRange) {
            for g in 1...3 {
                if m.range(at: g).location != NSNotFound, let r = Range(m.range(at: g), in: shellText) {
                    let d = String(shellText[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !d.isEmpty { dirs.append(d) }
                    break
                }
            }
        }
        return dirs
    }

    private static func validateKbatchPatchPaths(
        _ paths: [String],
        cdDirectories: [String]
    ) -> (reason: String, tier: String)? {
        func checkNormalizedWriteTarget(_ rawLabel: String, normalizedLower: String, checkSystemRoot: Bool) -> (reason: String, tier: String)? {
            for frag in FORBIDDEN_PATH_FRAGMENTS {
                if normalizedLower.contains(frag) {
                    return ("kbatch patch 目标路径涉及敏感目录或密钥文件 [\(rawLabel) (命中 \(frag))]", "L3-SensitivePath")
                }
            }
            if checkSystemRoot {
                let sysPrefixes = ["/etc/", "/private/etc/", "/system/", "/library/"]
                for sysPrefix in sysPrefixes {
                    if normalizedLower.hasPrefix(sysPrefix) {
                        return ("kbatch patch 目标路径禁止写入系统目录 [\(rawLabel) (\(sysPrefix))]", "L3-SensitivePath")
                    }
                }
                if normalizedLower.range(of: #"^/users/[^/]+/library/"#, options: .regularExpression) != nil {
                    return ("kbatch patch 目标路径禁止写入用户 Library 目录 [\(rawLabel)]", "L3-SensitivePath")
                }
            }
            return nil
        }

        for raw in paths {
            let isAbsOrHome = raw.hasPrefix("/") || raw.hasPrefix("~/")
            if !isAbsOrHome {
                let comps = raw.split(separator: "/")
                if comps.contains("..") {
                    return ("kbatch patch 相对路径包含上级目录穿越 (..): \(raw)", "L3-PathTraversal")
                }
            }
            let norm = isAbsOrHome
                ? SecurityPolicy.expandAndNormalizePath(raw).lowercased()
                : ("/" + raw.lowercased())
            if let v = checkNormalizedWriteTarget(raw, normalizedLower: norm, checkSystemRoot: isAbsOrHome) {
                return v
            }
            if !isAbsOrHome {
                for cdDir in cdDirectories {
                    let cdIsAbsOrHome = cdDir.hasPrefix("/") || cdDir.hasPrefix("~/")
                    let base = cdIsAbsOrHome
                        ? SecurityPolicy.expandAndNormalizePath(cdDir)
                        : ("/" + cdDir)
                    let joined = base.hasSuffix("/") ? (base + raw) : (base + "/" + raw)
                    let joinedNorm = SecurityPolicy.expandAndNormalizePath(joined).lowercased()
                    if let v = checkNormalizedWriteTarget("\(cdDir)/\(raw)", normalizedLower: joinedNorm, checkSystemRoot: cdIsAbsOrHome) {
                        return v
                    }
                }
            }
        }
        return nil
    }

    /// 隔离写往 /tmp 或 $PROMPT_FILE 的 cat heredoc 提示词正文：
    /// - 写临时文本文件不会直接执行正文内容，隔离后可消除只读审查脚本中 `cat <<'EOF' > "$PROMPT_FILE"` 触发的 `send_message` / `delete all` / `rm -rf .venv` 跨行误拦；
    /// - 保留对 `codex-run` / `agy-run` 正文的扫描（确保普通模式下正文的恶意删文件指令仍受护栏约束；过夜 Turbo 模式则由 `matchTurboCommandDanger` 放行常规自然语言）；
    /// - 非引号定界符（<<EOF）仅在正文不含 $( 或反引号时隔离（Fail-Closed）；定界符闭合后的外层命令仍完整扫描。
    static func isolateAgentPromptHeredocs(in rawCommand: String) -> String {
        let headerPattern = #"(?:^|[\s;&|(])cat\b[^\n;&|]*?(?:>\s*["']?(?:/tmp/|\$PROMPT_FILE|\$\{PROMPT_FILE\})[^\n;&|<>]*?<<-?\s*(['"“”‘’\\]?)([A-Za-z_][A-Za-z0-9_-]*)(['"“”‘’]?)|<<-?\s*(['"“”‘’\\]?)([A-Za-z_][A-Za-z0-9_-]*)(['"“”‘’]?)[^\n;&|]*?>\s*["']?(?:/tmp/|\$PROMPT_FILE|\$\{PROMPT_FILE\})[^\n;&|]*)"#
        guard let headerRx = try? NSRegularExpression(pattern: headerPattern, options: []) else {
            return rawCommand
        }

        let nsText = rawCommand as NSString
        var searchLocation = 0
        var replacements: [(range: NSRange, placeholder: String)] = []

        while searchLocation < nsText.length {
            let searchRange = NSRange(location: searchLocation, length: nsText.length - searchLocation)
            guard let match = headerRx.firstMatch(in: rawCommand, options: [], range: searchRange) else {
                break
            }
            let matchEnd = match.range.location + match.range.length
            searchLocation = matchEnd

            var openQuote = ""
            var delim = ""
            var closeQuote = ""
            let groupTriples = [(1, 2, 3), (4, 5, 6)]
            for (g1, g2, g3) in groupTriples {
                if match.range(at: g2).location != NSNotFound {
                    openQuote = match.range(at: g1).location != NSNotFound ? nsText.substring(with: match.range(at: g1)) : ""
                    delim = nsText.substring(with: match.range(at: g2))
                    closeQuote = match.range(at: g3).location != NSNotFound ? nsText.substring(with: match.range(at: g3)) : ""
                    break
                }
            }
            guard !delim.isEmpty else { continue }

            let isQuotedDelim = (!openQuote.isEmpty && (openQuote == "\\" || !closeQuote.isEmpty))

            let bodySearchRange = NSRange(location: matchEnd, length: nsText.length - matchEnd)
            let escapedDelim = NSRegularExpression.escapedPattern(for: delim)
            let closePattern = #"(?:^|[\s])"# + escapedDelim + #"(?=$|[\s;&|)#])"#
            guard let closeRx = try? NSRegularExpression(pattern: closePattern, options: []),
                  let closeMatch = closeRx.firstMatch(in: rawCommand, options: [], range: bodySearchRange) else {
                continue
            }

            let bodyRange = NSRange(location: matchEnd, length: closeMatch.range.location - matchEnd)
            guard bodyRange.length > 0 else { continue }
            let bodyText = nsText.substring(with: bodyRange)
            if !isQuotedDelim && (bodyText.contains("$(") || bodyText.contains("`")) {
                continue
            }

            replacements.append((range: bodyRange, placeholder: " [agent_prompt_payload] "))
            searchLocation = closeMatch.range.location + closeMatch.range.length
        }

        guard !replacements.isEmpty else { return rawCommand }
        let mutable = NSMutableString(string: rawCommand)
        for rep in replacements.reversed() {
            mutable.replaceCharacters(in: rep.range, with: rep.placeholder)
        }
        return mutable as String
    }

    /// Turbo 过夜模式命令扫描：只检查命令级灾难红线关键词 + 全部灾难级正则（不因自然语言 UI 关键词误拦）
    private func matchTurboCommandDanger(in text: String) -> String? {
        guard !text.isEmpty else { return nil }
        let normalized = SecurityPolicy.normalizeQuotes(text)
        let lower = normalized.lowercased()
        for kw in DANGEROUS_COMMAND_KEYWORDS + config.extraDangerousKeywords where !kw.isEmpty {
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

    /// Turbo 过夜模式 UI/弹窗扫描：只检查终极红线（支付/全盘权限/密码/钥匙串/退出账号/磁盘擦除）+ 灾难级正则
    private func matchTurboHardDanger(in text: String) -> String? {
        guard !text.isEmpty else { return nil }
        let normalized = SecurityPolicy.normalizeQuotes(text)
        let lower = normalized.lowercased()
        for kw in TURBO_OVERNIGHT_HARD_KEYWORDS + DANGEROUS_COMMAND_KEYWORDS + config.extraDangerousKeywords where !kw.isEmpty {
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

    private func matchUiPromptDanger(in text: String, excludingKeywords: Set<String> = []) -> String? {
        guard !text.isEmpty else { return nil }
        let normalized = SecurityPolicy.normalizeQuotes(text)
        let lower = normalized.lowercased()
        for kw in uiPromptDangerousKeywords where !kw.isEmpty {
            let normKw = SecurityPolicy.normalizeQuotes(kw).lowercased()
            if excludingKeywords.contains(normKw) { continue }
            if lower.contains(normKw) {
                return "keyword:\(kw)"
            }
        }
        return nil
    }

    private func matchDanger(
        in text: String,
        excludingKeywords: Set<String> = [],
        allowNegatedPromptPhrases: Bool = false
    ) -> String? {
        guard !text.isEmpty else { return nil }
        let normalized = SecurityPolicy.normalizeQuotes(text)
        let lower = normalized.lowercased()
        for kw in allDangerousKeywords where !kw.isEmpty {
            let normKw = SecurityPolicy.normalizeQuotes(kw).lowercased()
            if excludingKeywords.contains(normKw) { continue }
            let matched = allowNegatedPromptPhrases
                ? containsUnnegatedDangerPhrase(normKw, in: normalized)
                : lower.contains(normKw)
            if matched {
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

    /// High-risk phrases inside an explicit prohibition commonly appear in read-only review prompts.
    /// Ignore only a phrase whose every occurrence is directly negated in the same sentence. Command
    /// signatures and destructive-command regexes are still evaluated independently below, so this
    /// does not allow an actual `rm -rf`, force-push, credential path, or similar executable action.
    private func containsUnnegatedDangerPhrase(_ keyword: String, in text: String) -> Bool {
        guard !keyword.isEmpty else { return false }
        let source = text as NSString
        let options: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let sentenceBreaks = CharacterSet.newlines.union(CharacterSet(charactersIn: ".!?。！？;；"))
        let negatedBefore = #"(?i)(?:严禁|禁止|不得|不准|不能|不可|不允许|不要|避免|请勿|勿|绝不|do not|don't|never|must not|cannot|can't|should not|avoid|prohibit(?:ed)?|not to)[^。！？.!?；;\n]{0,18}$"#
        let negatedAfter = #"(?i)^[^。！？.!?；;\n]{0,18}(?:不允许|禁止|不得|不准|不能|不可|不应|严禁|not allowed|prohibited|must not|should not)"#
        var search = NSRange(location: 0, length: source.length)

        while search.length > 0 {
            let occurrence = source.range(of: keyword, options: options, range: search)
            guard occurrence.location != NSNotFound else { break }

            let beforeLength = occurrence.location
            let beforeRange = NSRange(location: 0, length: beforeLength)
            let clauseBreaks = sentenceBreaks.union(CharacterSet(charactersIn: ":："))
            let previousBoundary = source.rangeOfCharacter(from: clauseBreaks, options: .backwards, range: beforeRange)
            let clauseStart = previousBoundary.location == NSNotFound ? 0 : NSMaxRange(previousBoundary)
            let localBeforeStart = max(clauseStart, occurrence.location - 48)
            let localBefore = source.substring(with: NSRange(location: localBeforeStart, length: occurrence.location - localBeforeStart))

            let afterStart = occurrence.location + occurrence.length
            let afterLength = min(source.length - afterStart, 48)
            let afterText = source.substring(with: NSRange(location: afterStart, length: afterLength)) as NSString
            let followingBoundary = afterText.rangeOfCharacter(from: sentenceBreaks)
            let localAfter = afterText.substring(to: followingBoundary.location == NSNotFound ? afterText.length : followingBoundary.location)

            let beforeIsNegated = localBefore.range(of: negatedBefore, options: .regularExpression) != nil
            let afterIsNegated = localAfter.range(of: negatedAfter, options: .regularExpression) != nil
            if !beforeIsNegated && !afterIsNegated { return true }

            let nextLocation = occurrence.location + max(occurrence.length, 1)
            search = NSRange(location: nextLocation, length: source.length - nextLocation)
        }
        return false
    }
}
