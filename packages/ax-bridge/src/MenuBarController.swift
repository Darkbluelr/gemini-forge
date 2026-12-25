import Foundation
import AppKit
import ApplicationServices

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
            Logger.log("INFO", BrandDefaults.duplicateLaunchLogMessage)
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
        Logger.log("EXIT", BrandDefaults.safeExitLogMessage)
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
            tooltip = "\(appLabel) \(BrandDefaults.statusTooltipSuffix)：需要开启辅助功能权限"
        } else if stats.rateLimitTripped {
            symbolName = "exclamationmark.octagon.fill"
            tooltip = "\(appLabel) \(BrandDefaults.statusTooltipSuffix)：已触发频率保护"
        } else if isPaused {
            symbolName = "pause.circle"
            tooltip = "\(appLabel) \(BrandDefaults.statusTooltipSuffix)：已暂停"
        } else if config.dryRun {
            symbolName = "eye"
            tooltip = "\(appLabel) \(BrandDefaults.statusTooltipSuffix)：试运行中"
        } else if stats.unreadAlertCount > 0 {
            symbolName = "shield.lefthalf.filled"
            tooltip = "\(appLabel) \(BrandDefaults.statusTooltipSuffix)：有 \(stats.unreadAlertCount) 项待确认"
        } else {
            symbolName = "hand.tap.fill"
            tooltip = "\(appLabel) \(BrandDefaults.statusTooltipSuffix)：运行中"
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
        let isTurboMode = (config.policy.mode == "turbo_overnight")
        let policyLabel = isStrictMode ? "严格安全模式" : (isTurboMode ? "🌙 过夜 Turbo 模式" : "全自动模式")
        let effectiveRpm = isTurboMode ? max(config.policy.maxClicksPerMinute, 40) : config.policy.maxClicksPerMinute
        let delaySuffix: String = {
            guard config.humanDelayMaxMs > 0 else { return "" }
            let lo = Double(config.humanDelayMinMs) / 1000.0
            let hi = Double(config.humanDelayMaxMs) / 1000.0
            let loStr = lo.rounded() == lo ? "\(Int(lo))" : String(format: "%.1f", lo)
            let hiStr = hi.rounded() == hi ? "\(Int(hi))" : String(format: "%.1f", hi)
            return " · 延迟 \(loStr)-\(hiStr)s"
        }()
        let modeLine = NSMenuItem(title: "    模式：\(policyLabel)\(delaySuffix) · 限流 \(effectiveRpm)/分", action: nil, keyEquivalent: "")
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

                if let hp = item.handoffPrompt, !hp.isEmpty {
                    let launchClean = NSMenuItem(title: "🚀 开干净新窗接力", action: #selector(launchHandoverFromReview(_:)), keyEquivalent: "")
                    launchClean.target = self
                    launchClean.representedObject = item
                    sub.addItem(launchClean)

                    let copyPrompt = NSMenuItem(title: "📋 复制交接提示词", action: #selector(copyHandoffPromptFromReview(_:)), keyEquivalent: "")
                    copyPrompt.target = self
                    copyPrompt.representedObject = item
                    sub.addItem(copyPrompt)
                }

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
            ? "\(BrandDefaults.openDashboardMenuPrefix)（\(pendingCardCount) 项待确认）"
            : "\(BrandDefaults.openDashboardMenuPrefix) (127.0.0.1:\(BrandDefaults.defaultDashboardPort))"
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
        autoModeItem.state = (!isStrictMode && !isTurboMode) ? .on : .off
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

        let turboModeItem = NSMenuItem(
            title: "🌙 过夜 Turbo 模式",
            action: #selector(selectTurboOvernightMode),
            keyEquivalent: "3"
        )
        turboModeItem.target = self
        turboModeItem.state = isTurboMode ? .on : .off
        turboModeItem.toolTip = "夜间无人值守：自动放行项目文件夹/应用授权与常规开发工具，仅拦截删机/删库/支付/全盘权限/外发邮件等终极红线"
        menu.addItem(turboModeItem)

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
        autoSwitchItem.toolTip = "后台无障碍静默切页审批；配合下方前台防抢切策略，避免你在阅览或思考时被切走"
        menu.addItem(autoSwitchItem)

        let fgModeDesc: String = {
            if config.foregroundIdleBeforeSwitchMs < 0 {
                return "仅后台切换"
            } else if config.foregroundIdleBeforeSwitchMs == 0 {
                return "5秒全切"
            } else {
                return "前台\(max(1, config.foregroundIdleBeforeSwitchMs / 1000))秒"
            }
        }()
        let fgGuardItem = NSMenuItem(title: "前台防抢切 (\(fgModeDesc))", action: nil, keyEquivalent: "")
        fgGuardItem.toolTip = "控制 Target App 在系统前台时是否允许自动切去别的对话（不影响当前对话内的按钮放行）"
        let fgSubmenu = NSMenu()
        let fgChoices: [(title: String, value: Int, tip: String)] = [
            ("仅后台切换（前台不抢切 · 推荐）", -1, "只要目标 App 在前台，绝不切走当前对话；切到其他软件后立即恢复后台自动切页"),
            ("前台静置 30 秒后再切", 30000, "停留在目标 App 且键鼠完全不动满 30 秒后，才允许后台切走"),
            ("极速模式（前后台均 5 秒）", 0, "前后台统一使用 idle_before_switch_ms（默认 5 秒）")
        ]
        for choice in fgChoices {
            let item = NSMenuItem(title: choice.title, action: #selector(selectForegroundIdleSwitchMode(_:)), keyEquivalent: "")
            item.target = self
            item.tag = choice.value
            item.toolTip = choice.tip
            if choice.value < 0 {
                item.state = (config.foregroundIdleBeforeSwitchMs < 0) ? .on : .off
            } else {
                item.state = (config.foregroundIdleBeforeSwitchMs == choice.value) ? .on : .off
            }
            fgSubmenu.addItem(item)
        }
        fgGuardItem.submenu = fgSubmenu
        menu.addItem(fgGuardItem)

        let returnPrevItem = NSMenuItem(
            title: "审批后返回原对话",
            action: #selector(toggleReturnPrevious),
            keyEquivalent: ""
        )
        returnPrevItem.target = self
        returnPrevItem.state = config.returnToPreviousConversation ? .on : .off
        menu.addItem(returnPrevItem)

        // 决策 AI 模型配置子菜单（由 Swarm 调度器实时共享读取 config.json，彻底移除已废弃的旧版内置续跑开关）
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
        aiMenuItem.toolTip = "供 Swarm 调度器读取，用于研判中断会话是原地续跑、换新窗还是上报人工"
        let aiSubmenu = NSMenu()

        let judgeModeDesc: String = {
            if sr.isLLMEnabled && sr.isLLMConfigured {
                let modelShort = AXHelper.normalizeText(sr.llmModel, maxLength: 22)
                let effortSuffix = sr.llmReasoningEffort.isEmpty ? "" : " · \(sr.llmReasoningEffort)"
                return "当前：\(modelShort)\(effortSuffix)（调度器共享）"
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
        toggleLLMItem.toolTip = "开启后 Swarm 调度器将调用下方 OpenAI 兼容模型辅助决策，未开启则走纯规则"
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

        let openDashLogItem = NSMenuItem(title: BrandDefaults.openDashboardLogMenuTitle, action: #selector(openDashboardLogFile), keyEquivalent: "")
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

    @objc private func selectTurboOvernightMode() {
        applySecurityMode("turbo_overnight", label: "🌙 过夜 Turbo 模式")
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

    @objc private func selectForegroundIdleSwitchMode(_ sender: NSMenuItem) {
        let val = (sender.tag < 0) ? -1 : sender.tag
        config.foregroundIdleBeforeSwitchMs = val
        ConfigStore.save(config.toFileConfig(), to: config.effectiveConfigURL)
        Logger.log("CONFIG", "已切换前台防抢切模式: foreground_idle_before_switch_ms=\(val)")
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

    @objc private func copyHandoffPromptFromReview(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? PendingReviewItem,
              let prompt = item.handoffPrompt, !prompt.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(prompt, forType: .string)
        Logger.log("HANDOFF", "📋 已复制「\(item.conversationTitle)」的干净新窗交接提示词至剪贴板 (\(prompt.count) 字)")
        stats.lastEventSummary = "已复制交接提示词"
        updateStatusIcon()
    }

    @objc private func launchHandoverFromReview(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? PendingReviewItem,
              let prompt = item.handoffPrompt, !prompt.isEmpty else { return }
        Logger.log("HANDOFF", "🚀 人工一键触发干净新窗接力：「\(item.conversationTitle)」")
        stats.lastEventSummary = "正在开新窗接力..."
        updateStatusIcon()
        CleanWindowHandoffLauncher.launchStandalonePrompt(
            name: "handoff-\(AXHelper.normalizeText(item.conversationTitle, maxLength: 18))",
            prompt: prompt,
            projectPath: item.handoffProjectPath,
            dryRun: config.dryRun,
            ignoreKeyboardGuard: true
        ) { [weak self] ok, note in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if ok {
                    self.pendingReviews.removeAll { $0.key == item.key }
                    self.stats.swarmRespawnedCount += 1
                    self.stats.lastEventSummary = "已开干净新窗接力"
                    Logger.log("HANDOFF", "✅ 一键开干净新窗接力成功: \(note)")
                } else {
                    self.stats.lastEventSummary = "开新窗失败(可点复制)"
                    Logger.log("SWARM-WARN", "⚠️ 一键开干净新窗接力失败: \(note)")
                }
                self.updateStatusIcon()
            }
        }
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
        Logger.log("INSPECT", "开始后台极速 Dump 目标应用 UI 树 -> \(outURL.path)")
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
        if let env = ProcessInfo.processInfo.environment[BrandDefaults.swarmHomeEnvKey], !env.isEmpty {
            return env
        }
        return (FileManager.default.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent(BrandDefaults.defaultSwarmHomeDirName)
    }

    private func readPendingBoardCardCount() -> Int {
        let p = (swarmHomeDirPath() as NSString).appendingPathComponent(BrandDefaults.externalSupervisorCardsFileName)
        guard let data = FileManager.default.contents(atPath: p),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return 0
        }
        return arr.count
    }

    @objc private func openSwarmDashboard() {
        if let url = URL(string: BrandDefaults.defaultDashboardURL) {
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
        let logPath = (swarmHomeDirPath() as NSString).appendingPathComponent(BrandDefaults.dashboardLogFileName)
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
