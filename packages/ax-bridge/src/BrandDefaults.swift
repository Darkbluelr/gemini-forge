import Foundation

// ============================================================================
// MARK: - 仓库级品牌与默认常量（Gemini Forge / GeminiAXBridge）
// ============================================================================

enum BrandDefaults {
    /// 应用显示名称 / 进程识别名
    static let productName: String = "GeminiAXBridge"
    /// 应用 .app 包显示名称
    static let appBundleName: String = "GeminiAXBridge.app"
    /// CLI 命令行名称（用于 --help 用法展示）
    static let cliBinaryName: String = "gemini-ax-bridge"
    /// macOS Bundle Identifier（用于单实例检测、LaunchAgent 与 codesign 标识）
    static let bundleId: String = "com.gemini-forge.ax-bridge"
    /// DispatchQueue 标签前缀
    static let queueLabelPrefix: String = "com.gemini-forge.ax-bridge"

    /// Application Support 回退目录名
    static let appSupportDirName: String = "GeminiAXBridge"
    /// ~/Library/Logs 回退子路径
    static let userLogsSubpath: String = "Logs/GeminiAXBridge"
    /// 配置文件名
    static let configFileName: String = "config.json"
    /// 运行日志文件名
    static let logFileName: String = "ax-bridge.log"
    /// UI 树快照导出文件名
    static let inspectOutputFileName: String = "inspect_dump.txt"

    /// 默认托管目标应用名称（可被环境变量 TARGET_APP_NAME 或 config.json 覆盖）
    static let defaultTargetAppName: String = "Gemini"

    /// 外部 AI Supervisor / Swarm MCP 协作常量
    static let swarmHomeEnvKey: String = "SWARM_MCP_HOME"
    static let defaultSwarmHomeDirName: String = ".swarm-mcp"
    static let externalSupervisorLeaseFileName: String = "supervisor-active.json"
    static let externalSupervisorCardsFileName: String = "supervisor-cards.json"
    static let dashboardLogFileName: String = "dashboard.log"
    static let bridgeTokenFileName: String = "ax-bridge.token"
    static let launcherLockPath: String = "/tmp/swarm-window-launcher.lock"

    /// 可移植解析 swarm-window-launcher 路径：优先环境变量、标准安装前缀、用户目录及 PATH
    static var launcherBinaryPath: String {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        if let explicit = env["SWARM_WINDOW_LAUNCHER"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty,
           fm.isExecutableFile(atPath: explicit) {
            return explicit
        }
        let home = fm.homeDirectoryForCurrentUser.path as NSString
        var candidates: [String] = [
            home.appendingPathComponent(".local/bin/swarm-window-launcher"),
            home.appendingPathComponent(".local/lib/gemini-mcp/bin/swarm-window-launcher"),
            "/opt/homebrew/lib/gemini-mcp/bin/swarm-window-launcher",
            "/usr/local/lib/gemini-mcp/bin/swarm-window-launcher"
        ]
        if let pathEnv = env["PATH"], !pathEnv.isEmpty {
            for dir in pathEnv.split(separator: ":") {
                let candidate = (String(dir) as NSString).appendingPathComponent("swarm-window-launcher")
                candidates.append(candidate)
            }
        }
        for candidate in candidates where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return "/opt/homebrew/lib/gemini-mcp/bin/swarm-window-launcher"
    }

    static let defaultBridgePort: UInt16 = 56433
    static let defaultDashboardPort: Int = 56432
    static let defaultDashboardURL: String = "http://127.0.0.1:56432/"

    /// Swarm 断点续跑默认开关（GeminiAXBridge 默认交由外部 Node.js Supervisor 单调度器接管）
    static let defaultSwarmAutoResumeEnabled: Bool = false
    /// 普通蓝点会话巡检默认开关（与 config.example.json 保持一致）
    static let defaultResumeBlueDotGeneralChats: Bool = false

    /// 菜单栏文案与状态提示品牌常量
    static let statusTooltipSuffix: String = "助手"
    static let openDashboardMenuPrefix: String = "打开 Swarm 看板"
    static let openDashboardLogMenuTitle: String = "查看 Swarm 看板日志"
    static let duplicateLaunchLogMessage: String = "检测到 GeminiAXBridge 已在菜单栏运行，跳过重复启动。"
    static let safeExitLogMessage: String = "GeminiAXBridge 已安全退出。"
    static let externalSupervisorTakeoverBackLogMessage: String = "外部 AI Supervisor 已离线或暂停，GeminiAXBridge 内置断点续跑自动无缝接回兜底。"
}

let APP_BUNDLE_ID: String = BrandDefaults.bundleId
