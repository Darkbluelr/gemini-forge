import Foundation
import AppKit
import ApplicationServices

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

struct PendingReviewItem {
    let key: String
    let timestamp: Date
    let conversationId: String?
    let conversationTitle: String
    let toolName: String?
    let tier: String
    let reason: String
    let isErrorAlert: Bool
    let handoffPrompt: String?
    let handoffProjectPath: String?

    init(
        key: String,
        timestamp: Date,
        conversationId: String?,
        conversationTitle: String,
        toolName: String?,
        tier: String,
        reason: String,
        isErrorAlert: Bool,
        handoffPrompt: String? = nil,
        handoffProjectPath: String? = nil
    ) {
        self.key = key
        self.timestamp = timestamp
        self.conversationId = conversationId
        self.conversationTitle = conversationTitle
        self.toolName = toolName
        self.tier = tier
        self.reason = reason
        self.isErrorAlert = isErrorAlert
        self.handoffPrompt = handoffPrompt
        self.handoffProjectPath = handoffProjectPath
    }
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
    case pressFailed
    case blocked
    case skipped
}

struct ActiveSwitchedConversation {
    let id: String
    let title: String
    let previousId: String?
    let previousTitle: String?
    let switchedAt: Date
    var scansAfterSwitch: Int
    var scrolledToBottom: Bool
}

struct PendingReturnTarget {
    let id: String
    let title: String
    let readyAfter: Date
    let source: String         // "approval" | "bridge"
    let switchedToId: String?
    let retryCount: Int

    init(
        id: String,
        title: String,
        readyAfter: Date,
        source: String = "approval",
        switchedToId: String? = nil,
        retryCount: Int = 0
    ) {
        self.id = id
        self.title = title
        self.readyAfter = readyAfter
        self.source = source
        self.switchedToId = switchedToId
        self.retryCount = retryCount
    }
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
    let config: Config
    private let safetyGuard: SafetyGuard
    private let swarmAutoResume = SwarmAutoResumeCoordinator()
    let onEvent: (String, String, PendingReviewItem?) -> Void

    let scanQueue = DispatchQueue(label: "\(BrandDefaults.queueLabelPrefix).scanner", qos: .userInitiated)
    let uiLock = NSLock()
    private var uiSnapshot = WatcherUISnapshot()
    var lastSidebarElements: [String: AXUIElement] = [:]
    var lastCandidateWindows: [AXUIElement] = []
    private var lastSidebarToggleButton: AXUIElement? = nil
    var cachedSidebarEntries: [SidebarConversationInfo] = []
    var cachedSidebarIsPartial: Bool = false
    var cachedSidebarUpdatedAt: Date = .distantPast
    var cachedOpenId: String = ""
    var cachedOpenTitle: String = ""

    enum ScanPriority: Int, Comparable {
        case low = 0
        case normal = 1
        case urgent = 2

        static func < (lhs: ScanPriority, rhs: ScanPriority) -> Bool {
            return lhs.rawValue < rhs.rawValue
        }
    }

    struct DelayedClickEntry {
        let readyAt: Date
        var lastSeenAt: Date
    }

    static func scanPriority(for reason: String) -> ScanPriority {
        if reason == "human_delay_ready" {
            return .urgent
        }
        switch reason {
        case "post_debounce",
             "retry_axpress",
             "retry_missing_button",
             "after_scroll_bottom",
             "after_flagged_switch",
             "retry_after_chat_budget",
             "post_bridge_yield",
             "defer_keyboard_active",
             "initial_attach",
             "manual_expand_sidebar",
             "after_auto_expand_sidebar",
             "check_return_previous",
             "quarantine_return_previous",
             "quarantine_timeout_return_previous",
             "extend_return_previous",
             "defer_return_launcher_lock",
             "retry_return_previous",
             "swarm_return_previous",
             "bridge_return_previous":
            return .normal
        default:
            return .low
        }
    }

    static func shouldKeepExistingScheduledScan(
        existingReason: String,
        existingFireAt: Date,
        incomingReason: String,
        incomingFireAt: Date
    ) -> Bool {
        let existingPrio = scanPriority(for: existingReason)
        let incomingPrio = scanPriority(for: incomingReason)
        if existingPrio > incomingPrio {
            return true
        }
        if existingPrio < incomingPrio {
            return false
        }
        if existingReason.hasPrefix("AX") && incomingReason.hasPrefix("AX") {
            return false
        }
        return existingFireAt <= incomingFireAt
    }

    static func shouldReplacePendingRescanReason(current: String?, incoming: String) -> Bool {
        guard let cur = current else { return true }
        return scanPriority(for: incoming) >= scanPriority(for: cur)
    }

    static func shouldPruneDelayedClick(lastSeenAt: Date, now: Date, ttlSeconds: TimeInterval = 15.0) -> Bool {
        return now.timeIntervalSince(lastSeenAt) >= ttlSeconds
    }

    static func hasCheckedChatBottomForSwitch(hitChatBudget: Bool, chatNodeCount: Int) -> Bool {
        return !hitChatBudget || chatNodeCount >= 120
    }

    /// 高频布局/轮询事件下对侧边栏 AXOutline 扫描做节流，避免 SwiftUI List/NSOutlineView 反复触发重排抖动
    static func shouldThrottleSidebarScan(
        reason: String,
        hasFreshCache: Bool,
        cacheAgeSeconds: TimeInterval,
        hasActiveSwitch: Bool,
        hasPendingReturn: Bool,
        minIntervalSeconds: TimeInterval = 2.0
    ) -> Bool {
        guard hasFreshCache, !hasActiveSwitch, !hasPendingReturn else { return false }
        guard cacheAgeSeconds >= 0 && cacheAgeSeconds < minIntervalSeconds else { return false }
        return reason == "AXLayoutChanged"
            || reason == "AXLiveRegionChanged"
            || reason == "AXLoadComplete"
            || reason == "fallback_poll"
    }

    private var observer: AXObserver?
    private var attachedElements = Set<AXElementBox>()
    private var pendingScanWorkItem: DispatchWorkItem?
    private var pendingScanReason: String?
    private var pendingScanFireAt: Date = .distantPast
    private var fallbackTimer: DispatchSourceTimer?

    let scanStateLock = NSLock()
    var scanScheduledOrRunning: Bool = false
    var bridgeWaitersCount: Int = 0
    var pendingRescanReason: String? = nil
    private var lastGlobalClickTime: Date = .distantPast
    private var lastSidebarSwitchTime: Date = .distantPast
    private var lastObservedAppIsActive: Bool = false
    private var foregroundBecameActiveAt: Date? = nil
    private var _hasActiveApprovalSwitch: Bool = false
    var hasActiveApprovalSwitch: Bool {
        uiLock.lock()
        defer { uiLock.unlock() }
        return _hasActiveApprovalSwitch
    }
    var activeSwitchedConversation: ActiveSwitchedConversation? = nil {
        didSet {
            uiLock.lock()
            _hasActiveApprovalSwitch = (activeSwitchedConversation != nil)
            uiLock.unlock()
        }
    }
    var pendingReturnTarget: PendingReturnTarget? = nil
    private var quarantinedConversations: [String: Date] = [:]
    private var retryEligibleAtByConversation: [String: Date] = [:]
    private var flaggedFirstSeen: [String: Date] = [:]
    private var alertedKeys = Set<String>()
    private var hasSeededInitialErrors: Bool = false
    private var previouslyHadSidebar: Bool = false
    private var sidebarAutoExpandAttempts: Int = 0
    private var lastSidebarAutoExpandTime: Date = .distantPast
    private var clickTimestampsLastMinute: [Date] = []
    private var recentButtonClicks: [String: Date] = [:]
    private var consecutiveClicksByFingerprint: [String: (count: Int, lastAt: Date)] = [:]
    private var failedPressRetriesByFingerprint: [String: (count: Int, lastAt: Date)] = [:]
    private var failedSwitchCooldown: [String: Date] = [:]
    private var recentBlockedLogs: [String: Date] = [:]
    private var pendingDelayedClicks: [String: DelayedClickEntry] = [:]
    private var answeredElicitationQuestions: [String: Date] = [:]
    private var unflaggedStreakByConvId: [String: Int] = [:]
    private var lastVerboseScanLogTime: Date = .distantPast
    private var _isStopped: Bool = false

    var isStopped: Bool {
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
            self.retryEligibleAtByConversation.removeAll()
            self.activeSwitchedConversation = nil
            self.consecutiveClicksByFingerprint.removeAll()
            self.failedPressRetriesByFingerprint.removeAll()
            self.failedSwitchCooldown.removeAll()
            self.updateUISnapshot(currentOpenId: nil, currentOpenTitle: nil, titleById: nil, sidebarCollapsed: nil)
        }
    }

    func invalidateSidebarCache() {
        uiLock.lock()
        cachedSidebarEntries = []
        lastSidebarElements = [:]
        cachedSidebarIsPartial = true
        cachedSidebarUpdatedAt = .distantPast
        cachedOpenId = ""
        cachedOpenTitle = ""
        uiLock.unlock()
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
    func findLiveSidebarConversationButton(targetId: String?, targetTitleLower: String) -> AXUIElement? {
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
            // 跳过主聊天区的 AXScrollArea（不含 AXOutline），避免把节点预算耗在聊天记录上；
            // 若包含 AXOutline，直接复用轻量 fastSidebarSnapshot（先可视行、未命中再非滚动 AXRows），绝不走重型 fastWatchSnapshot / AXChildren
            if snap.role == "AXScrollArea" {
                guard let outline = snap.children.first(where: { AXHelper.role($0) == "AXOutline" }) else { return nil }
                func matchIn(_ entries: [DeepSidebarEntry]) -> AXUIElement? {
                    if let tid = targetId, !tid.isEmpty,
                       let hit = entries.first(where: { $0.info.id == tid }) {
                        return hit.element
                    }
                    if !targetTitleLower.isEmpty {
                        if let exact = entries.first(where: { $0.info.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetTitleLower }) {
                            return exact.element
                        }
                        if let fuzzy = entries.first(where: {
                            let pLow = $0.info.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            return !pLow.isEmpty && (pLow.contains(targetTitleLower) || targetTitleLower.contains(pLow))
                        }) {
                            return fuzzy.element
                        }
                    }
                    return nil
                }
                let visEntries = SwarmSidebarScanner.readOutlineEntries(outline: outline, scrollPosition: nil, maxRows: 50, preferVisibleRowsOnly: true)
                if let hit = matchIn(visEntries) { return hit }
                let allEntries = SwarmSidebarScanner.readOutlineRowsNonScrolling(outline: outline, scrollPosition: nil, maxRows: 120)
                return matchIn(allEntries)
            }
            let kids = (snap.role == "AXOutline")
                ? Array(AXHelper.outlineRowsPreferVisible(elem).rows.prefix(100))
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

    func updateUISnapshot(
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
        pendingScanReason = nil
        pendingScanFireAt = .distantPast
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

    func scheduleScan(reason: String, delayMs: Int) {
        guard !isStopped else { return }
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.scheduleScan(reason: reason, delayMs: delayMs)
            }
            return
        }
        let clampedDelayMs = max(0, delayMs)
        let incomingFireAt = Date().addingTimeInterval(Double(clampedDelayMs) / 1000.0)
        if let existingItem = pendingScanWorkItem,
           !existingItem.isCancelled,
           let existingReason = pendingScanReason,
           Self.shouldKeepExistingScheduledScan(
               existingReason: existingReason,
               existingFireAt: pendingScanFireAt,
               incomingReason: reason,
               incomingFireAt: incomingFireAt
           ) {
            return
        }

        pendingScanWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingScanWorkItem = nil
            self.pendingScanReason = nil
            self.pendingScanFireAt = .distantPast
            self.triggerBackgroundScan(reason: reason)
        }
        pendingScanWorkItem = item
        pendingScanReason = reason
        pendingScanFireAt = incomingFireAt
        if clampedDelayMs == 0 {
            DispatchQueue.main.async(execute: item)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(clampedDelayMs), execute: item)
        }
    }

    private func hasBridgeWaiter() -> Bool {
        scanStateLock.lock()
        defer { scanStateLock.unlock() }
        return bridgeWaitersCount > 0
    }

    private func triggerBackgroundScan(reason: String) {
        // 真正的单飞合并：在进入串行 scanQueue 之前加锁去重；高优先级 human_delay_ready 不被低优先级轮询/AX 通知覆盖
        scanStateLock.lock()
        if scanScheduledOrRunning || bridgeWaitersCount > 0 {
            if Self.shouldReplacePendingRescanReason(current: pendingRescanReason, incoming: reason) {
                pendingRescanReason = reason
            }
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
                    let nextDelayMs = (Self.scanPriority(for: r) == .urgent) ? 0 : (self.config.eventCoalesceMs)
                    DispatchQueue.main.async { [weak self] in
                        self?.scheduleScan(reason: r, delayMs: nextDelayMs)
                    }
                }
            }
            guard !self.isStopped, !self.app.isTerminated else { return }
            self.performScan(reason: reason)
        }
    }

    func performScan(reason: String) {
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
        let scanStartCFA = CFAbsoluteTimeGetCurrent()
        let isUrgentButtonScan = (reason == "human_delay_ready" || reason == "defer_keyboard_active" || activeSwitchedConversation != nil)
        uiLock.lock()
        let sidebarCacheAge = Date().timeIntervalSince(cachedSidebarUpdatedAt)
        let hasCachedSidebar = !cachedSidebarEntries.isEmpty
        let hasFreshSidebarCache = hasCachedSidebar && sidebarCacheAge < 8.0
        uiLock.unlock()
        let shouldSkipSidebarRowsThisPass = Self.shouldThrottleSidebarScan(
            reason: reason,
            hasFreshCache: hasCachedSidebar,
            cacheAgeSeconds: sidebarCacheAge,
            hasActiveSwitch: activeSwitchedConversation != nil,
            hasPendingReturn: pendingReturnTarget != nil
        )
        let chatWallLimit: TimeInterval = isUrgentButtonScan ? 1.5 : 1.0
        let sidebarWallLimit: TimeInterval = hasFreshSidebarCache ? 0.8 : 1.5
        let totalWallLimit: TimeInterval = isUrgentButtonScan ? 2.4 : 1.8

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
        uiLock.lock()
        lastCandidateWindows = candidateWindows
        uiLock.unlock()

        let windowTitles: [String] = candidateWindows.map { AXHelper.normalizeText(AXHelper.title($0)) }
        let primaryWindowTitle = windowTitles.first ?? ""
        let primaryWindowFrame = candidateWindows.first.flatMap { AXHelper.frame($0) }
        let chatWindowCount = max(1, candidateWindows.enumerated().filter { idx, _ in
            !(idx < windowTitles.count && AXHelper.isNonChatUtilityWindowTitle(windowTitles[idx]))
        }.count)
        let perWindowChatWallLimit: TimeInterval = chatWindowCount > 1
            ? max(0.55, chatWallLimit / Double(min(chatWindowCount, 3)))
            : chatWallLimit
        let effectiveTotalWallLimit: TimeInterval = chatWindowCount > 1
            ? min(3.6, totalWallLimit + 0.6 * Double(chatWindowCount - 1))
            : totalWallLimit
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
        var chatStartCFA: CFAbsoluteTime = 0
        var sidebarStartCFA: CFAbsoluteTime = 0
        var matchedCount = 0
        var actedInThisPass = false
        var waitingDelayInThisPass = false
        var coolingDownInThisPass = false
        var pressRetryInThisPass = false
        var blockedInThisPass = false
        var hitChatBudget = false
        var hitCurrentWinChatBudget = false
        var anyWinHitChatBudget = false
        var hitSidebarBudget = false
        var hitSidebarRowCap = false
        var yieldedForBridge = false
        var skippedSidebarDueToThrottle = false

        // 多开窗口逐窗状态（避免第 1 窗超预算饿死第 2/3 窗，并确保按钮帧/标题/免打扰按所在窗口精准判定）
        var currentScanWindow: AXUIElement? = candidateWindows.first
        var currentScanWindowTitle: String = primaryWindowTitle
        var currentScanWindowFrame: CGRect? = primaryWindowFrame
        var currentScanWindowIsFront: Bool = true
        var currentWindowExcluded = isAnyWindowTitleExcluded([primaryWindowTitle])

        func dfs(_ element: AXUIElement, depth: Int, insideSidebar: Bool, insideSelectedRow: Bool) {
            if self.hasBridgeWaiter() {
                yieldedForBridge = true
                return
            }
            guard !actedInThisPass, !waitingDelayInThisPass, !pressRetryInThisPass, !isStopped, !yieldedForBridge, depth <= config.maxDepth, nodeCount < config.maxNodes else {
                if nodeCount >= config.maxNodes {
                    if insideSidebar { hitSidebarBudget = true } else { hitChatBudget = true }
                }
                return
            }
            if insideSidebar {
                guard !hitSidebarBudget, !waitingDelayInThisPass, !coolingDownInThisPass, !pressRetryInThisPass else { return }
                sidebarNodeCount += 1
                if sidebarStartCFA == 0 {
                    sidebarStartCFA = CFAbsoluteTimeGetCurrent()
                } else if sidebarNodeCount % 8 == 0 {
                    let nowCFA = CFAbsoluteTimeGetCurrent()
                    if (nowCFA - sidebarStartCFA) > sidebarWallLimit || (nowCFA - scanStartCFA) > effectiveTotalWallLimit {
                        hitSidebarBudget = true
                        return
                    }
                }
            } else {
                guard !hitCurrentWinChatBudget, !waitingDelayInThisPass, !pressRetryInThisPass else { return }
                chatNodeCount += 1
                if chatStartCFA == 0 {
                    chatStartCFA = CFAbsoluteTimeGetCurrent()
                } else if chatNodeCount % 8 == 0 {
                    let nowCFA = CFAbsoluteTimeGetCurrent()
                    if (nowCFA - chatStartCFA) > perWindowChatWallLimit || (nowCFA - scanStartCFA) > effectiveTotalWallLimit {
                        hitCurrentWinChatBudget = true
                        anyWinHitChatBudget = true
                        return
                    }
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
                foundSidebarOutline = true
                // 若主聊天区已命中待放行按钮（拟人延迟或刚点击冷却期），跳过侧边栏遍历，避免高负载下拖慢点击/确认
                if waitingDelayInThisPass || coolingDownInThisPass || pressRetryInThisPass { return }
                if shouldSkipSidebarRowsThisPass {
                    skippedSidebarDueToThrottle = true
                    return
                }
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

            if r == "AXScrollArea" && !nowInSidebar {
                // 侧边栏 AXOutline 外层 AXScrollArea 至多包裹 AXOutline 与滚动条；在此拦截并优先用 AXVisibleRows 读取行，
                // 彻底避免对 AXOutline 调用 fastWatchSnapshot / kAXChildrenAttribute 导致 SwiftUI List 重排抖动
                let outlineChild = snap.children.count <= 8 ? snap.children.first(where: { AXHelper.role($0) == "AXOutline" }) : nil
                if let outline = outlineChild {
                    // 多开窗口时若前一个窗口已扫过同一套侧边栏，后续窗口跳过重复扫侧边栏，省 IPC 并避免抖动
                    if foundSidebarOutline && !currentScanWindowIsFront { return }
                    foundSidebarOutline = true
                    if waitingDelayInThisPass || coolingDownInThisPass || pressRetryInThisPass { return }
                    if shouldSkipSidebarRowsThisPass {
                        skippedSidebarDueToThrottle = true
                        return
                    }
                    for selRow in AXHelper.elementsAttr(outline, kAXSelectedRowsAttribute) {
                        selectedSidebarRows.insert(AXElementBox(element: selRow))
                    }
                    let outlineRes = AXHelper.outlineRowsPreferVisible(outline)
                    if outlineRes.usedVisibleOnly || outlineRes.rows.count > 38 {
                        hitSidebarRowCap = true
                    }
                    for row in outlineRes.rows.prefix(38) {
                        dfs(row, depth: depth + 2, insideSidebar: true, insideSelectedRow: false)
                        if actedInThisPass || waitingDelayInThisPass || pressRetryInThisPass || isStopped || yieldedForBridge { break }
                        if hitSidebarBudget || coolingDownInThisPass { break }
                    }
                    return
                } else if mainChatScrollArea == nil {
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
                        let openConvId = findOpenConversationId(in: allSidebarEntries, windowTitles: [currentScanWindowTitle])
                        switch tryHandleMatchedButton(
                            element,
                            matchedTitle: hitTitle,
                            labelSource: "\(resolved.source):\"\(resolved.label)\"",
                            reason: reason,
                            currentConvId: openConvId,
                            windowFrame: currentScanWindowFrame,
                            targetWindow: currentScanWindow,
                            isFrontWindow: currentScanWindowIsFront
                        ) {
                        case .acted:
                            actedInThisPass = true
                            return
                        case .waitingDelay:
                            waitingDelayInThisPass = true
                            return
                        case .coolingDown:
                            coolingDownInThisPass = true
                        case .pressFailed:
                            pressRetryInThisPass = true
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
                        let openConvId = findOpenConversationId(in: allSidebarEntries, windowTitles: [currentScanWindowTitle])
                        switch tryHandleElicitationCard(
                            qCard,
                            windowTitle: currentScanWindowTitle,
                            reason: reason,
                            currentConvId: openConvId,
                            targetWindow: currentScanWindow,
                            isFrontWindow: currentScanWindowIsFront
                        ) {
                        case .acted:
                            actedInThisPass = true
                            return
                        case .waitingDelay:
                            waitingDelayInThisPass = true
                            return
                        case .coolingDown:
                            coolingDownInThisPass = true
                        case .pressFailed:
                            pressRetryInThisPass = true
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
                        let openConvId = findOpenConversationId(in: allSidebarEntries, windowTitles: [currentScanWindowTitle])
                        switch tryHandleMatchedButton(
                            target.element,
                            matchedTitle: hitTitle,
                            labelSource: "viaText:\(target.role)",
                            reason: reason,
                            currentConvId: openConvId,
                            windowFrame: currentScanWindowFrame,
                            targetWindow: currentScanWindow,
                            isFrontWindow: currentScanWindowIsFront
                        ) {
                        case .acted:
                            actedInThisPass = true
                            return
                        case .waitingDelay:
                            waitingDelayInThisPass = true
                            return
                        case .coolingDown:
                            coolingDownInThisPass = true
                        case .pressFailed:
                            pressRetryInThisPass = true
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
                            return
                        case .coolingDown:
                            coolingDownInThisPass = true
                        case .pressFailed:
                            pressRetryInThisPass = true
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
                            return
                        case .coolingDown:
                            coolingDownInThisPass = true
                        case .pressFailed:
                            pressRetryInThisPass = true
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
            // 侧边栏扫描前 38 行（约 11 行固定导航/笔记本 + 前 27 个固定/活跃会话），兼顾置顶/15并发/已完成缓冲与极速
            if r == "AXOutline" && kids.count > 38 {
                hitSidebarRowCap = true
            }
            let effectiveKids: [AXUIElement]
            if r == "AXOutline" && kids.count > 38 {
                effectiveKids = Array(kids.prefix(38))
            } else if !nowInSidebar && (r == "AXTable" || r == "AXList") {
                // 主聊天消息表仅保留尾部最新若干条行，避免遍历数十轮超长历史消息占满 chatWallLimit
                let chatRowCap = forceTailScroll ? 28 : 10
                effectiveKids = kids.count > chatRowCap ? Array(kids.prefix(chatRowCap)) : kids
            } else if !nowInSidebar && (r == "AXScrollArea" || r == "AXGroup") && kids.count > 20 {
                // Gemini 新版聊天容器为 AXScrollArea > AXGroup > [AXColumn, AXRow...]：保留底部最新 12 轮及顶部少量控件
                let tailCap = forceTailScroll ? 32 : 12
                var combined = Array(kids.prefix(tailCap))
                var seenSet = Set(combined.map { AXElementBox(element: $0) })
                for k in kids.suffix(4) {
                    let b = AXElementBox(element: k)
                    if seenSet.insert(b).inserted {
                        combined.append(k)
                    }
                }
                effectiveKids = combined
            } else {
                effectiveKids = kids
            }
            for child in effectiveKids {
                dfs(child, depth: depth + 1, insideSidebar: nowInSidebar, insideSelectedRow: nowSelectedRow)
                if actedInThisPass || waitingDelayInThisPass || pressRetryInThisPass || isStopped || yieldedForBridge { break }
                if nowInSidebar && (hitSidebarBudget || coolingDownInThisPass) { break }
                if !nowInSidebar && hitCurrentWinChatBudget { break }
            }
        }

        for (idx, win) in candidateWindows.enumerated() {
            let winTitle = idx < windowTitles.count ? windowTitles[idx] : ""
            if AXHelper.isNonChatUtilityWindowTitle(winTitle) {
                continue
            }
            currentScanWindow = win
            currentScanWindowTitle = winTitle
            currentScanWindowFrame = AXHelper.frame(win)
            currentScanWindowIsFront = (idx == 0)
            currentWindowExcluded = isAnyWindowTitleExcluded([winTitle])
            chatStartCFA = 0
            hitCurrentWinChatBudget = false
            dfs(win, depth: 0, insideSidebar: false, insideSelectedRow: false)
            if actedInThisPass || waitingDelayInThisPass || pressRetryInThisPass || isStopped || yieldedForBridge { break }
            if (CFAbsoluteTimeGetCurrent() - scanStartCFA) >= effectiveTotalWallLimit { break }
        }
        hitChatBudget = anyWinHitChatBudget

        // 若主聊天区因单轮内容过长触发 hitChatBudget 提前退出而未能遍历到侧边栏，补扫一次轻量可见侧边栏行，防止长对话永久饿死后台红旗切页与缓存
        if !foundSidebarOutline && hitChatBudget && !shouldSkipSidebarRowsThisPass && !actedInThisPass && !waitingDelayInThisPass && !coolingDownInThisPass && !pressRetryInThisPass && !isStopped && !yieldedForBridge {
            let chatWins = candidateWindows.enumerated().compactMap { idx, win -> AXUIElement? in
                if idx < windowTitles.count && AXHelper.isNonChatUtilityWindowTitle(windowTitles[idx]) { return nil }
                return win
            }
            if let containers = SwarmSidebarScanner.findSidebarContainers(in: chatWins) {
                let deepEntries = SwarmSidebarScanner.readOutlineEntries(
                    outline: containers.outline,
                    scrollPosition: nil,
                    maxRows: 38,
                    preferVisibleRowsOnly: true,
                    isCancelled: { [weak self] in
                        guard let self = self else { return true }
                        if self.hasBridgeWaiter() {
                            yieldedForBridge = true
                            return true
                        }
                        return self.isStopped || self.app.isTerminated
                    }
                )
                if !yieldedForBridge && !deepEntries.isEmpty {
                    foundSidebarOutline = true
                    if deepEntries.count >= 25 {
                        hitSidebarRowCap = true
                    }
                    for entry in deepEntries where !seenSidebarIds.contains(entry.info.id) {
                        seenSidebarIds.insert(entry.info.id)
                        allSidebarEntries.append((entry.info, entry.element))
                        if entry.info.isSelected && config.isConversationExcluded(id: entry.info.id, title: entry.info.title) {
                            currentWindowExcluded = true
                        }
                    }
                }
            }
        }
        let hitBudgetLimit = hitChatBudget || hitSidebarBudget

        // 缓存当前打开会话、红旗/侧边栏元素句柄与轻量快照（不向菜单栏倾倒全量历史会话）
        var elemMap: [String: AXUIElement] = [:]
        var titleMap: [String: String] = [:]
        for entry in allSidebarEntries {
            elemMap[entry.info.id] = entry.element
            titleMap[entry.info.id] = entry.info.title
        }
        let preferredOpenId = activeSwitchedConversation?.id ?? pendingReturnTarget?.switchedToId
        let preferredOpenTitle = activeSwitchedConversation?.title ?? preferredOpenId.flatMap { titleMap[$0] }
        let openConvIdNow = findOpenConversationId(
            in: allSidebarEntries,
            windowTitles: windowTitles,
            preferredId: preferredOpenId,
            preferredTitle: preferredOpenTitle
        )
        let selectedConvTitle = allSidebarEntries.first(where: { $0.info.isSelected })?.info.title
        let openConvTitleNow = selectedConvTitle ?? stripGeminiPrefix(primaryWindowTitle)
        let sidebarPassUninterrupted = foundSidebarOutline && !skippedSidebarDueToThrottle && !hitSidebarBudget && !actedInThisPass && !waitingDelayInThisPass && !coolingDownInThisPass && !pressRetryInThisPass && !isStopped && !yieldedForBridge
        uiLock.lock()
        if sidebarPassUninterrupted && !elemMap.isEmpty {
            lastSidebarElements = elemMap
        } else if !elemMap.isEmpty {
            for (k, v) in elemMap { lastSidebarElements[k] = v }
        }
        if !allSidebarEntries.isEmpty {
            let freshInfos = allSidebarEntries.map { $0.info }
            if sidebarPassUninterrupted {
                cachedSidebarEntries = freshInfos
                cachedSidebarIsPartial = hitSidebarRowCap
                cachedSidebarUpdatedAt = Date()
            } else if cachedSidebarEntries.isEmpty {
                cachedSidebarEntries = freshInfos
                cachedSidebarIsPartial = true
                // 残缺首扫不刷新 cachedSidebarUpdatedAt，防止 /sidebar 把残缺列表当新鲜缓存返回
            } else {
                // 提前中断扫描（命中审批按钮/冷却/预算/Bridge让权）时，仅增量合并已扫条目并标为 partial，
                // 绝不刷新 cachedSidebarUpdatedAt，并清理旧行重复 isSelected
                let freshHasSelected = freshInfos.contains { $0.isSelected }
                let freshById = Dictionary(freshInfos.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
                let existingIds = Set(cachedSidebarEntries.map { $0.id })
                let newOnes = freshInfos.filter { !existingIds.contains($0.id) }
                let updatedExisting: [SidebarConversationInfo] = cachedSidebarEntries.map { old in
                    if let fresh = freshById[old.id] {
                        return fresh
                    }
                    if freshHasSelected && old.isSelected {
                        return SidebarConversationInfo(
                            id: old.id,
                            title: old.title,
                            isFlagged: old.isFlagged,
                            isError: old.isError,
                            isSelected: false,
                            isInProgress: old.isInProgress,
                            isReady: old.isReady
                        )
                    }
                    return old
                }
                cachedSidebarEntries = Array((newOnes + updatedExisting).prefix(60))
                cachedSidebarIsPartial = true
            }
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
        let isSidebarCollapsed = (!hitBudgetLimit && !skippedSidebarDueToThrottle && !actedInThisPass && !waitingDelayInThisPass && !coolingDownInThisPass && !pressRetryInThisPass && !foundSidebarOutline)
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
            currentOpenId: skippedSidebarDueToThrottle ? nil : .some(openConvIdNow),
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
        if !hasSeededInitialErrors && foundSidebarOutline && !skippedSidebarDueToThrottle {
            for entry in allSidebarEntries where entry.info.isError {
                alertedKeys.insert("err:\(entry.info.id)")
            }
            hasSeededInitialErrors = true
        } else if foundSidebarOutline && !skippedSidebarDueToThrottle {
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
        if !hitSidebarBudget && foundSidebarOutline && !skippedSidebarDueToThrottle {
            let seenById = Dictionary(allSidebarEntries.map { ($0.info.id, $0.info) }, uniquingKeysWith: { _, latest in latest })
            // 仅当会话明确可见且红旗已消失，或隔离超过 30m TTL 时才解除隔离；绝不因滚出前 48 行而误清隔离！
            quarantinedConversations = quarantinedConversations.filter { cid, quarantinedAt in
                if now.timeIntervalSince(quarantinedAt) >= 1800.0 { return false }
                if let info = seenById[cid] {
                    return info.isFlagged
                }
                return true
            }
            retryEligibleAtByConversation = retryEligibleAtByConversation.filter { cid, _ in
                guard let info = seenById[cid] else { return true }
                return info.isFlagged
            }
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
        func scheduleApprovalReturn(from active: ActiveSwitchedConversation, reason: String) {
            guard config.returnToPreviousConversation,
                  let prevId = active.previousId,
                  let prevTitle = active.previousTitle,
                  !prevId.isEmpty,
                  prevId != active.id else { return }
            pendingReturnTarget = PendingReturnTarget(
                id: prevId,
                title: prevTitle,
                readyAfter: now.addingTimeInterval(1.2),
                source: "approval",
                switchedToId: active.id,
                retryCount: 0
            )
            DispatchQueue.main.async { [weak self] in
                self?.scheduleScan(reason: reason, delayMs: 1300)
            }
        }

        // A previously switched-to flagged conversation gets a fresh inspection window once its
        // bounded no-button retry time arrives, including when no return target was available.
        if activeSwitchedConversation == nil,
           let openId = openConvIdNow,
           let retryAt = retryEligibleAtByConversation[openId],
           now >= retryAt,
           let entry = flaggedEntries.first(where: { $0.info.id == openId }) {
            retryEligibleAtByConversation.removeValue(forKey: openId)
            activeSwitchedConversation = ActiveSwitchedConversation(
                id: entry.info.id,
                title: entry.info.title,
                previousId: nil,
                previousTitle: nil,
                switchedAt: now,
                scansAfterSwitch: 0,
                scrolledToBottom: false
            )
        }

        if var active = activeSwitchedConversation {
            if let curOpen = openConvIdNow, !curOpen.isEmpty, curOpen != active.id {
                // 当前视口已被用户或外部桥接切离目标红旗会话，绝不把别页未找到按钮、点击或拦截误判为 active.id 的状态
                activeSwitchedConversation = nil
            } else if actedInThisPass {
                scheduleApprovalReturn(from: active, reason: "check_return_previous")
                activeSwitchedConversation = nil
            } else if waitingDelayInThisPass || coolingDownInThisPass || pressRetryInThisPass {
                // 正在等待拟人随机延迟或刚点击后的冷却确认期，保持当前红旗会话等待状态不误隔离
            } else if hitChatBudget {
                // 主聊天区本轮因 Gemini 高负载未扫完，不计入失败次数也不提前隔离，稍后复扫
                DispatchQueue.main.async { [weak self] in
                    self?.scheduleScan(reason: "retry_after_chat_budget", delayMs: 600)
                }
            } else if blockedInThisPass {
                quarantinedConversations[active.id] = now
                Logger.log("QUARANTINE", "红旗会话「\(active.title)」(\(active.id)) 触发安全拦截，已暂缓自动切换直至你处理完红旗消失。")
                scheduleApprovalReturn(from: active, reason: "quarantine_return_previous")
                activeSwitchedConversation = nil
                updateUISnapshot(currentOpenId: nil, currentOpenTitle: nil, titleById: nil, sidebarCollapsed: nil)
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
                let retryDelayMs = AXPressRetryPolicy.missingButtonRetryDelay(
                    scansAfterSwitch: active.scansAfterSwitch,
                    elapsed: now.timeIntervalSince(active.switchedAt)
                ) ?? AXPressRetryPolicy.missingButtonRetryDelayMs
                retryEligibleAtByConversation[active.id] = now.addingTimeInterval(Double(retryDelayMs) / 1000.0)
                Logger.log("RETRY", "切换并滚底扫描「\(active.title)」后仍未发现可自动放行的按钮，\(retryDelayMs / 1000) 秒后重新检查；安全拦截与卡片无响应仍使用独立隔离。")
                scheduleApprovalReturn(from: active, reason: "retry_return_previous")
                activeSwitchedConversation = nil
                updateUISnapshot(currentOpenId: nil, currentOpenTitle: nil, titleById: nil, sidebarCollapsed: nil)
                DispatchQueue.main.async { [weak self] in
                    self?.scheduleScan(reason: "retry_missing_button", delayMs: retryDelayMs)
                }
            } else {
                active.scansAfterSwitch += 1
                activeSwitchedConversation = active
            }
        } else if actedInThisPass, let ret = pendingReturnTarget {
            // 连续放行了同一会话的第二张卡片，延后切回原会话的时间窗口
            pendingReturnTarget = PendingReturnTarget(
                id: ret.id,
                title: ret.title,
                readyAfter: now.addingTimeInterval(1.2),
                source: ret.source,
                switchedToId: ret.switchedToId,
                retryCount: ret.retryCount
            )
            DispatchQueue.main.async { [weak self] in
                self?.scheduleScan(reason: "extend_return_previous", delayMs: 1300)
            }
        }

        // 当前已打开会话若触发拦截，同步隔离其红旗 ID（避免已隔离的当前会话饿死其余后台红旗会话）
        let openConvAlreadyQuarantined = (openConvIdNow != nil && quarantinedConversations[openConvIdNow!] != nil)
        if blockedInThisPass {
            for entry in flaggedEntries where isEntryCurrentlyOpen(entry.info, openConvId: openConvIdNow, windowTitles: windowTitles, entries: allSidebarEntries) {
                quarantinedConversations[entry.info.id] = now
            }
            updateUISnapshot(currentOpenId: nil, currentOpenTitle: nil, titleById: nil, sidebarCollapsed: nil)
        }
        let allowSwitchDespiteCurrentBlocked = !blockedInThisPass || openConvAlreadyQuarantined

        let launcherBusy = SwarmLauncherLock.isActive()
        let chatBottomChecked = Self.hasCheckedChatBottomForSwitch(hitChatBudget: hitChatBudget, chatNodeCount: chatNodeCount)

        // 尝试切换至下一个未隔离的后台红旗会话（若主聊天区已扫底部至少 120 节点且无待点/冷却卡，即使超大历史消息触发预算上限也不饿死后台红旗）
        var attemptedSwitchThisPass = false
        if !launcherBusy && !actedInThisPass && !waitingDelayInThisPass && !coolingDownInThisPass && !pressRetryInThisPass && chatBottomChecked && allowSwitchDespiteCurrentBlocked && activeSwitchedConversation == nil &&
           config.autoSwitchFlaggedConversations && !flaggedEntries.isEmpty {
            attemptedSwitchThisPass = trySwitchToFlaggedConversation(
                flaggedEntries,
                allSidebarEntries: allSidebarEntries,
                openConvId: openConvIdNow,
                windowTitles: windowTitles,
                candidateWindows: candidateWindows
            )
        }

        // 仍有其他待处理且未隔离的后台红旗会话时，保持 pendingReturnTarget 待命、直接顺序清空队列，避免 A -> B -> A -> C -> A 来回弹跳
        let hasOtherSwitchableFlag = config.autoSwitchFlaggedConversations && flaggedEntries.contains { entry in
            let cid = entry.info.id
            if quarantinedConversations[cid] != nil { return false }
            if let retryAt = retryEligibleAtByConversation[cid], retryAt > now { return false }
            if let failAt = failedSwitchCooldown[cid], now.timeIntervalSince(failAt) < 12.0 { return false }
            return !isEntryCurrentlyOpen(entry.info, openConvId: openConvIdNow, windowTitles: windowTitles, entries: allSidebarEntries)
        }

        // 若审批/桥接巡检已完成且所有待切红旗均已处理，自动静默切回原本正在看的会话（批量开窗或用户正在操作鼠标/滚动时推迟，绝不抢页面）
        if !actedInThisPass && !waitingDelayInThisPass && !coolingDownInThisPass && !pressRetryInThisPass && chatBottomChecked && allowSwitchDespiteCurrentBlocked &&
           !attemptedSwitchThisPass && !hasOtherSwitchableFlag && activeSwitchedConversation == nil,
           let ret = pendingReturnTarget,
           now >= ret.readyAfter {
            let isBridgeReturn = (ret.source != "approval")
            let returnTag = isBridgeReturn ? "BRIDGE-RETURN" : "RETURN"

            if let expectedSwitchedId = ret.switchedToId, !expectedSwitchedId.isEmpty,
               let curOpen = openConvIdNow, !curOpen.isEmpty,
               curOpen != expectedSwitchedId && curOpen != ret.id {
                // 用户已手动切换到其他会话，尊重人工选择，直接取消自动切回
                Logger.log(returnTag, "检测到当前会话已手动切换（当前=\(curOpen)，原切入=\(expectedSwitchedId)），取消自动切回原会话「\(ret.title)」")
                pendingReturnTarget = nil
            } else if launcherBusy {
                pendingReturnTarget = PendingReturnTarget(
                    id: ret.id,
                    title: ret.title,
                    readyAfter: now.addingTimeInterval(2.0),
                    source: ret.source,
                    switchedToId: ret.switchedToId,
                    retryCount: ret.retryCount
                )
                DispatchQueue.main.async { [weak self] in
                    self?.scheduleScan(reason: "defer_return_launcher_lock", delayMs: 2200)
                }
            } else if isUserActivelyInteracting(with: candidateWindows, respectForegroundGuard: false) {
                // 若用户在 Gemini 中主动点击了界面，取消自动切回，尊重人工浏览；仅移动/滚轮则顺延等待（且切回原会话不被“前台不抢切”卡死）
                let clickIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
                if app.isActive && clickIdle < 2.0 {
                    pendingReturnTarget = nil
                } else {
                    pendingReturnTarget = PendingReturnTarget(
                        id: ret.id,
                        title: ret.title,
                        readyAfter: now.addingTimeInterval(1.5),
                        source: ret.source,
                        switchedToId: ret.switchedToId,
                        retryCount: ret.retryCount
                    )
                }
            } else {
                let alreadyOnReturnTarget: Bool = {
                    if !ret.id.isEmpty, let curOpen = openConvIdNow, !curOpen.isEmpty {
                        return curOpen == ret.id
                    }
                    return isConversationCurrentlyOpen(convTitle: ret.title, windowTitles: windowTitles)
                }()
                if alreadyOnReturnTarget {
                    pendingReturnTarget = nil
                } else {
                    let targetBtn = allSidebarEntries.first(where: { $0.info.id == ret.id })?.element
                        ?? findLiveSidebarConversationButton(targetId: ret.id, targetTitleLower: ret.title.lowercased())
                    var switchedBack = false
                    if let btn = targetBtn {
                        let winTitleProvider: () -> [String] = {
                            candidateWindows.map { AXHelper.normalizeText(AXHelper.title($0)) }
                        }
                        let err = AXHelper.activateSidebarItem(btn, expectedTitle: ret.title, windowTitlesProvider: winTitleProvider)
                        if err == .success {
                            switchedBack = true
                            pendingReturnTarget = nil
                            if isBridgeReturn {
                                Logger.log("BRIDGE-RETURN", "后台巡检/续跑已完成，已自动切回原会话「\(ret.title)」")
                                onEvent("RETURN", "后台巡检/续跑已切回原会话「\(ret.title)」", nil)
                            } else {
                                Logger.log("RETURN", "审批已完成，已自动静默切回原会话「\(ret.title)」")
                                onEvent("RETURN", "已切回原会话「\(ret.title)」", nil)
                            }
                        }
                    }
                    if !switchedBack {
                        let nextRetry = ret.retryCount + 1
                        if nextRetry > 2 {
                            Logger.log(returnTag, "切回原会话「\(ret.title)」连续失败（已重试 2 次），已放弃自动切回")
                            pendingReturnTarget = nil
                        } else {
                            pendingReturnTarget = PendingReturnTarget(
                                id: ret.id,
                                title: ret.title,
                                readyAfter: now.addingTimeInterval(1.2),
                                source: ret.source,
                                switchedToId: ret.switchedToId,
                                retryCount: nextRetry
                            )
                            DispatchQueue.main.async { [weak self] in
                                self?.scheduleScan(reason: "retry_return_previous", delayMs: 1300)
                            }
                        }
                    }
                }
            }
        }

        // Swarm 断点续跑巡检：常规轮询仅在空闲且无红旗审批/切换/开窗互斥锁时运行；手动点「立即巡检」时不受 hitChatBudget/blockedInThisPass 阻断
        let manualSwarmRequested = swarmAutoResume.hasForcedScanPending
        let normalIdleForSwarm = !launcherBusy && !actedInThisPass && !waitingDelayInThisPass && !coolingDownInThisPass && !pressRetryInThisPass && chatBottomChecked &&
            !blockedInThisPass && !attemptedSwitchThisPass && !hasOtherSwitchableFlag &&
            activeSwitchedConversation == nil && pendingReturnTarget == nil && foundSidebarOutline && !skippedSidebarDueToThrottle
        if normalIdleForSwarm || (!launcherBusy && manualSwarmRequested && !actedInThisPass && !waitingDelayInThisPass && !pressRetryInThisPass) {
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
                    return self.isStopped || self.app.isTerminated || self.hasBridgeWaiter()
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
                runOnScanQueue: { [weak self] work in
                    guard let self = self else { return }
                    self.scanQueue.async(execute: work)
                },
                onEvent: onEvent,
                onScheduleReturn: { [weak self] pid, ptitle, switchedToId in
                    guard let self = self else { return }
                    self.scanQueue.async { [weak self] in
                        guard let self = self, !self.isStopped else { return }
                        if let existing = self.pendingReturnTarget {
                            self.pendingReturnTarget = PendingReturnTarget(
                                id: existing.id,
                                title: existing.title,
                                readyAfter: Date().addingTimeInterval(1.2),
                                source: existing.source,
                                switchedToId: switchedToId ?? existing.switchedToId,
                                retryCount: 0
                            )
                        } else {
                            self.pendingReturnTarget = PendingReturnTarget(
                                id: pid,
                                title: ptitle,
                                readyAfter: Date().addingTimeInterval(1.2),
                                source: "bridge",
                                switchedToId: switchedToId,
                                retryCount: 0
                            )
                        }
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

    func stripGeminiPrefix(_ windowTitle: String) -> String {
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

    struct OpenConversationCandidate {
        let id: String
        let title: String
        let isSelected: Bool
    }

    static func resolveOpenConversationId(
        entries: [OpenConversationCandidate],
        cachedTitleById: [String: String],
        windowTitles: [String],
        preferredId: String? = nil,
        preferredTitle: String? = nil
    ) -> String? {
        if let selected = entries.first(where: { $0.isSelected }), !selected.id.isEmpty {
            return selected.id
        }

        let normPreferredId = (preferredId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedPreferredTitle: String = {
            let raw = (preferredTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty { return raw }
            if !normPreferredId.isEmpty, let cached = cachedTitleById[normPreferredId] {
                return cached.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return ""
        }()
        let preferredMatchesWindow = !normPreferredId.isEmpty && !resolvedPreferredTitle.isEmpty &&
            AXHelper.windowTitleMatchesConversation(convTitle: resolvedPreferredTitle, windowTitles: windowTitles)

        let entryMatches = entries.filter {
            !$0.id.isEmpty && AXHelper.windowTitleMatchesConversation(convTitle: $0.title, windowTitles: windowTitles)
        }
        if !entryMatches.isEmpty {
            if !normPreferredId.isEmpty, entryMatches.contains(where: { $0.id == normPreferredId }) {
                return normPreferredId
            }
            if entryMatches.count == 1 {
                return preferredMatchesWindow ? normPreferredId : entryMatches[0].id
            }
            return preferredMatchesWindow ? normPreferredId : nil
        }

        let cacheMatches = cachedTitleById.filter {
            !$0.key.isEmpty && AXHelper.windowTitleMatchesConversation(convTitle: $0.value, windowTitles: windowTitles)
        }
        if !cacheMatches.isEmpty {
            if !normPreferredId.isEmpty, cacheMatches[normPreferredId] != nil {
                return normPreferredId
            }
            if cacheMatches.count == 1 {
                return preferredMatchesWindow ? normPreferredId : cacheMatches.first?.key
            }
            return preferredMatchesWindow ? normPreferredId : nil
        }

        return preferredMatchesWindow ? normPreferredId : nil
    }

    static func isEntryOpenCandidate(
        id: String,
        title: String,
        isSelected: Bool,
        openConvId: String?,
        windowTitles: [String],
        entries: [OpenConversationCandidate] = []
    ) -> Bool {
        if isSelected { return true }
        if !id.isEmpty, let openId = openConvId, !openId.isEmpty {
            return openId == id
        }
        if !entries.isEmpty {
            let titleMatchCount = entries.reduce(0) { count, entry in
                AXHelper.windowTitleMatchesConversation(convTitle: entry.title, windowTitles: windowTitles) ? count + 1 : count
            }
            if titleMatchCount > 1 && AXHelper.windowTitleMatchesConversation(convTitle: title, windowTitles: windowTitles) {
                return false
            }
        }
        return AXHelper.windowTitleMatchesConversation(convTitle: title, windowTitles: windowTitles)
    }

    private func isEntryCurrentlyOpen(
        _ info: SidebarConversationInfo,
        openConvId: String?,
        windowTitles: [String],
        entries: [(info: SidebarConversationInfo, element: AXUIElement)] = []
    ) -> Bool {
        let candidates = entries.map { OpenConversationCandidate(id: $0.info.id, title: $0.info.title, isSelected: $0.info.isSelected) }
        return Self.isEntryOpenCandidate(
            id: info.id,
            title: info.title,
            isSelected: info.isSelected,
            openConvId: openConvId,
            windowTitles: windowTitles,
            entries: candidates
        )
    }

    func findOpenConversationId(
        in entries: [(info: SidebarConversationInfo, element: AXUIElement)],
        windowTitles: [String],
        preferredId: String? = nil,
        preferredTitle: String? = nil
    ) -> String? {
        uiLock.lock()
        let cachedMap = uiSnapshot.titleById
        uiLock.unlock()
        let candidates = entries.map { OpenConversationCandidate(id: $0.info.id, title: $0.info.title, isSelected: $0.info.isSelected) }
        return Self.resolveOpenConversationId(
            entries: candidates,
            cachedTitleById: cachedMap,
            windowTitles: windowTitles,
            preferredId: preferredId,
            preferredTitle: preferredTitle
        )
    }

    private func isConversationCurrentlyOpen(convTitle: String, windowTitles: [String]) -> Bool {
        return AXHelper.windowTitleMatchesConversation(convTitle: convTitle, windowTitles: windowTitles)
    }

    func currentForegroundActiveElapsed(appIsActive: Bool, now: Date = Date()) -> TimeInterval? {
        uiLock.lock()
        defer { uiLock.unlock() }
        if appIsActive {
            if !lastObservedAppIsActive || foregroundBecameActiveAt == nil {
                foregroundBecameActiveAt = now
            }
            lastObservedAppIsActive = true
            return max(0.0, now.timeIntervalSince(foregroundBecameActiveAt ?? now))
        } else {
            lastObservedAppIsActive = false
            foregroundBecameActiveAt = nil
            return nil
        }
    }

    func keyboardGuardSeconds() -> TimeInterval {
        return max(5.0, Double(max(0, config.idleBeforeSwitchMs)) / 1000.0)
    }

    /// 判断用户当前是否正在操作键盘/语音输入（全局任意 App）、在目标应用输入框起草内容，或处于前台阅读保护/鼠标交互期（与 /sidebar 共用单一快照口径）
    func isUserActivelyInteracting(
        with candidateWindows: [AXUIElement],
        checkDraft: Bool = true,
        respectForegroundGuard: Bool = true
    ) -> Bool {
        let isActive = app.isActive
        let fgElapsed = respectForegroundGuard ? currentForegroundActiveElapsed(appIsActive: isActive, now: Date()) : nil
        let snap = AXHelper.captureInputGuardSnapshot(
            graceSeconds: keyboardGuardSeconds(),
            appIsActive: isActive,
            idleBeforeSwitchMs: config.idleBeforeSwitchMs,
            foregroundIdleBeforeSwitchMs: config.foregroundIdleBeforeSwitchMs,
            respectForegroundGuard: respectForegroundGuard,
            foregroundActiveElapsed: fgElapsed,
            candidateWindows: candidateWindows,
            ownerPid: pid,
            checkDraft: checkDraft
        )
        return snap.userInteracting
    }

    @discardableResult
    private func trySwitchToFlaggedConversation(
        _ flaggedEntries: [(info: SidebarConversationInfo, element: AXUIElement)],
        allSidebarEntries: [(info: SidebarConversationInfo, element: AXUIElement)],
        openConvId: String?,
        windowTitles: [String],
        candidateWindows: [AXUIElement]
    ) -> Bool {
        let now = Date()
        clickTimestampsLastMinute = clickTimestampsLastMinute.filter { now.timeIntervalSince($0) < 60.0 }
        guard clickTimestampsLastMinute.count < effectiveMaxClicksPerMinute() else { return false }

        let sinceSwitchMs = Int(now.timeIntervalSince(lastSidebarSwitchTime) * 1000)
        guard sinceSwitchMs >= config.sidebarSwitchCooldownMs else { return false }

        if isUserActivelyInteracting(with: candidateWindows) {
            return false
        }

        // 记录切换前用户原本正在看的会话（优先保留 pendingReturnTarget；否则用当前真实打开会话）
        var prevId: String? = pendingReturnTarget?.id
        var prevTitle: String? = pendingReturnTarget?.title
        if prevId == nil {
            if let openEntry = allSidebarEntries.first(where: { isEntryCurrentlyOpen($0.info, openConvId: openConvId, windowTitles: windowTitles, entries: allSidebarEntries) }) {
                prevId = openEntry.info.id
                prevTitle = openEntry.info.title
            }
        }

        let winTitleProvider: () -> [String] = {
            candidateWindows.map { AXHelper.normalizeText(AXHelper.title($0)) }
        }

        for entry in flaggedEntries {
            let cand = entry.info
            if quarantinedConversations[cand.id] != nil { continue }
            if let retryAt = retryEligibleAtByConversation[cand.id], retryAt > now { continue }
            if let failAt = failedSwitchCooldown[cand.id], now.timeIntervalSince(failAt) < 12.0 { continue }
            if isEntryCurrentlyOpen(cand, openConvId: openConvId, windowTitles: windowTitles, entries: allSidebarEntries) {
                // 若该红旗会话正打开在某个被最小化的多开窗口中，将其恢复并置顶以便下一轮立刻扫描点击
                for (wIdx, w) in candidateWindows.enumerated() where wIdx < windowTitles.count {
                    if AXHelper.windowTitleMatchesConversation(convTitle: cand.title, windowTitles: [windowTitles[wIdx]]),
                       AXHelper.boolAttr(w, kAXMinimizedAttribute) == true {
                        _ = AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                        _ = AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
                        _ = AXUIElementPerformAction(w, kAXRaiseAction as CFString)
                        lastSidebarSwitchTime = now
                        Logger.log("WINDOW", "红旗会话「\(cand.title)」位于已最小化窗口，已自动还原并置顶准备审查")
                        DispatchQueue.main.async { [weak self] in
                            self?.scheduleScan(reason: "after_unminimize_window", delayMs: 500)
                        }
                        return true
                    }
                }
                continue
            }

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
                retryEligibleAtByConversation.removeValue(forKey: cand.id)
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

    private func effectiveMaxClicksPerMinute() -> Int {
        if config.policy.mode.lowercased() == "turbo_overnight" {
            return max(config.policy.maxClicksPerMinute, 40)
        }
        return config.policy.maxClicksPerMinute
    }

    /// 多开窗口场景下，当待点击按钮位于非前台窗口或最小化窗口时，自动还原并置顶该窗口后再执行点击
    private func raiseWindowForClickIfNeeded(_ targetWindow: AXUIElement?, isFrontWindow: Bool, contextLabel: String) {
        guard !isFrontWindow, let win = targetWindow else { return }
        if AXHelper.boolAttr(win, kAXMinimizedAttribute) == true {
            _ = AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        _ = AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        usleep(80_000)
        Logger.log("WINDOW", "多开窗口检测到非前台窗口待审批卡片（\(contextLabel)），已自动切至该窗口执行点击")
    }

    private func tryHandleMatchedButton(
        _ button: AXUIElement,
        matchedTitle: String,
        labelSource: String,
        reason: String,
        currentConvId: String?,
        windowFrame: CGRect? = nil,
        targetWindow: AXUIElement? = nil,
        isFrontWindow: Bool = true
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
                quarantinedConversations[targetCid] = now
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
        if let failRec = failedPressRetriesByFingerprint[fingerprint],
           failRec.count >= 3,
           now.timeIntervalSince(failRec.lastAt) < Double(AXPressRetryPolicy.pressFailureCooldownMs) / 1000.0 {
            // AXPress 连续失败达上限时的短退避（绝不触发 STUCK-Card 永久隔离）
            let elapsedMs = Int(now.timeIntervalSince(failRec.lastAt) * 1000)
            let retryDelayMs = max(100, AXPressRetryPolicy.pressFailureCooldownMs - elapsedMs + 100)
            DispatchQueue.main.async { [weak self] in
                self?.scheduleScan(reason: "retry_axpress", delayMs: retryDelayMs)
            }
            return .pressFailed
        }

        clickTimestampsLastMinute = clickTimestampsLastMinute.filter { now.timeIntervalSince($0) < 60.0 }
        let maxPerMin = effectiveMaxClicksPerMinute()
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
            context: ctx,
            conversationId: currentConvId ?? activeSwitchedConversation?.id,
            conversationTitle: convTitle.isEmpty ? (activeSwitchedConversation?.title ?? "") : convTitle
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
            let extraDiag = (decision.tier == "L3-EmptyContext") ? Self.emptyContextDiagnostic(for: button) : ""
            Logger.log(
                "BLOCKED",
                "[\(decision.tier)] 拦截按钮 \"\(matchedTitle)\" (\(labelSource)) | 原因: \(decision.reason) | 卡片内容: \(ctx.displayTextForLog.isEmpty ? "(空)" : ctx.displayTextForLog)\(extraDiag)"
            )
            onEvent("BLOCKED", "已拦截「\(ctx.toolName ?? matchedTitle)」", review)
            return .blocked
        }

        // 拟人随机延迟（非阻塞）+ 全局键盘护栏：仅保留单次检查与活跃续期，绝不在键盘/队列顺延超过 15s 时清除成熟凭证导致重摇
        let delayKey = "\(ctx.windowTitle)|\(ctx.toolName ?? "")|\(matchedTitle)|\(ctx.displayTextForLog.prefix(120))"
        if let outcome = waitForDelayAndKeyboardGuard(
            delayKey: delayKey,
            now: now,
            dryRun: config.dryRun,
            onScheduleDelayLog: { waitSecStr in
                Logger.log("DELAY", "[\(decision.tier)] 安全预检通过，拟人延迟 \(waitSecStr)s 后放行「\(ctx.toolName ?? matchedTitle)」")
                onEvent("DELAY", "等待 \(waitSecStr)s 后放行「\(ctx.toolName ?? matchedTitle)」", nil)
            }
        ) {
            return outcome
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

        raiseWindowForClickIfNeeded(targetWindow, isFrontWindow: isFrontWindow, contextLabel: convTitle.isEmpty ? matchedTitle : convTitle)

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

        if err == .success {
            lastGlobalClickTime = now
            recentButtonClicks[fingerprint] = now
            consecutiveClicksByFingerprint[fingerprint] = (count: (prevStrike?.count ?? 0) + 1, lastAt: now)
            failedPressRetriesByFingerprint.removeValue(forKey: fingerprint)
            clickTimestampsLastMinute.append(now)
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
            // AXPress 失败（如瞬时 -25204/-25205）绝不计入 consecutiveClicksByFingerprint / STUCK-Card 隔离，仅记录独立有界重试计数
            lastGlobalClickTime = now
            let prevFail = (failedPressRetriesByFingerprint[fingerprint].flatMap { now.timeIntervalSince($0.lastAt) < 30.0 ? $0.count : nil }) ?? 0
            let nextFail = prevFail + 1
            failedPressRetriesByFingerprint[fingerprint] = (count: nextFail, lastAt: now)
            let retryDelayMs = AXPressRetryPolicy.delayAfterPressFailure(count: nextFail)
            Logger.log(
                "WARN",
                "AXPress 失败 -> \"\(matchedTitle)\" (AXError=\(err.rawValue), retry=\(nextFail), nextScan=\(retryDelayMs)ms, trigger=\(reason)) | 卡片内容: \(ctx.displayTextForLog)"
            )
            DispatchQueue.main.async { [weak self] in
                self?.scheduleScan(reason: "retry_axpress", delayMs: retryDelayMs)
            }
            return .pressFailed
        }
    }

    /// 自动处理 Gemini 澄清提问多选卡片：默认经拟人延迟点击第 1 个选项，多选/末题时自动点击「下一题 / 提交」
    private func tryHandleElicitationCard(
        _ card: AXHelper.ElicitationCardInfo,
        windowTitle: String,
        reason: String,
        currentConvId: String?,
        targetWindow: AXUIElement? = nil,
        isFrontWindow: Bool = true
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
        let maxPerMin = effectiveMaxClicksPerMinute()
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

        // 拟人随机延迟（非阻塞）+ 全局键盘护栏，与审批卡片共享同一延迟/续期机制
        let delayKey = fingerprint
        if let outcome = waitForDelayAndKeyboardGuard(
            delayKey: delayKey,
            now: now,
            dryRun: config.dryRun,
            onScheduleDelayLog: { waitSecStr in
                Logger.log("DELAY", "[\(decision.tier)] 拟人延迟 \(waitSecStr)s 后选择 \(actionTag) (页码: \(card.pageIndicator.isEmpty ? "单题" : card.pageIndicator))")
                onEvent("DELAY", "等待 \(waitSecStr)s 后选\(actionTag)", nil)
            }
        ) {
            return outcome
        }

        if config.dryRun {
            lastGlobalClickTime = now
            recentButtonClicks[fingerprint] = now
            if isOptionClick { answeredElicitationQuestions[qKey] = now }
            Logger.log("DRY-RUN", "[\(decision.tier)] 模拟点击澄清提问 \(actionTag) (trigger=\(reason)) | 问题: \(card.questionText.prefix(160))")
            onEvent("DRY-RUN", "演练选择\(actionTag)", nil)
            return .acted
        }

        raiseWindowForClickIfNeeded(targetWindow, isFrontWindow: isFrontWindow, contextLabel: convTitle.isEmpty ? "澄清提问" : convTitle)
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

    private func waitForDelayAndKeyboardGuard(
        delayKey: String,
        now: Date,
        dryRun: Bool,
        onScheduleDelayLog: (String) -> Void
    ) -> MatchOutcome? {
        let minDelayMs = max(0, config.humanDelayMinMs)
        let maxDelayMs = max(minDelayMs, config.humanDelayMaxMs)
        if maxDelayMs > 0 {
            if var entry = pendingDelayedClicks[delayKey] {
                entry.lastSeenAt = now
                pendingDelayedClicks[delayKey] = entry
                if now < entry.readyAt {
                    return .waitingDelay
                }
            } else {
                let waitMs = (minDelayMs == maxDelayMs) ? minDelayMs : Int.random(in: minDelayMs...maxDelayMs)
                pendingDelayedClicks[delayKey] = DelayedClickEntry(
                    readyAt: now.addingTimeInterval(Double(waitMs) / 1000.0),
                    lastSeenAt: now
                )
                let waitSecStr = String(format: "%.1f", Double(waitMs) / 1000.0)
                onScheduleDelayLog(waitSecStr)
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(waitMs + 80)) { [weak self] in
                    self?.scheduleScan(reason: "human_delay_ready", delayMs: 0)
                }
                return .waitingDelay
            }
        }

        if dryRun {
            pendingDelayedClicks.removeValue(forKey: delayKey)
            return nil
        }

        // 全局键盘护栏：只要用户正按住任意键或 5 秒内有键盘/语音活动，延后自动点击且保留已到期的延迟凭证避免重摇
        if AXHelper.isKeyboardActive(graceSeconds: keyboardGuardSeconds()) {
            DispatchQueue.main.async { [weak self] in
                self?.scheduleScan(reason: "defer_keyboard_active", delayMs: 700)
            }
            return .waitingDelay
        }

        pendingDelayedClicks.removeValue(forKey: delayKey)
        return nil
    }

    private func pruneCooldownMaps() {
        let now = Date()
        let ttl = max(Double(config.sameButtonCooldownMs) / 1000.0 * 2.0, 10.0)
        recentButtonClicks = recentButtonClicks.filter { now.timeIntervalSince($0.value) < ttl }
        consecutiveClicksByFingerprint = consecutiveClicksByFingerprint.filter { now.timeIntervalSince($0.value.lastAt) < 45.0 }
        failedPressRetriesByFingerprint = failedPressRetriesByFingerprint.filter { now.timeIntervalSince($0.value.lastAt) < 30.0 }
        quarantinedConversations = quarantinedConversations.filter { now.timeIntervalSince($0.value) < 1800.0 }
        failedSwitchCooldown = failedSwitchCooldown.filter { now.timeIntervalSince($0.value) < 15.0 }
        // 与 300s 拦截日志去重窗口对齐（320s），避免每 60s 提前清理导致重复刷屏与提示音
        recentBlockedLogs = recentBlockedLogs.filter { now.timeIntervalSince($0.value) < 320.0 }
        // Expired entries remain until consumed so an already-open flagged chat can resume its scan.
        retryEligibleAtByConversation = retryEligibleAtByConversation.filter { now.timeIntervalSince($0.value) < 3600.0 }
        // 仅清理超过 15s 未再出现在界面上的卡片延迟记录（卡片仍在屏幕等待键盘/语音结束时不误清）
        pendingDelayedClicks = pendingDelayedClicks.filter { !Self.shouldPruneDelayedClick(lastSeenAt: $0.value.lastSeenAt, now: now) }
        answeredElicitationQuestions = answeredElicitationQuestions.filter { now.timeIntervalSince($0.value) < 45.0 }
    }

    private static func emptyContextDiagnostic(for button: AXUIElement) -> String {
        let role = AXHelper.role(button)
        let sub = AXHelper.subrole(button)
        let bid = AXHelper.identifier(button)
        let f = AXHelper.frame(button).map { "(\(Int($0.origin.x)),\(Int($0.origin.y)),\(Int($0.width))x\(Int($0.height)))" } ?? "?"
        var chain: [String] = []
        var cur = AXHelper.elementAttr(button, kAXParentAttribute)
        while let p = cur, chain.count < 5 {
            let pr = AXHelper.role(p)
            if pr == "AXApplication" { break }
            let pid = AXHelper.identifier(p)
            let pd = AXHelper.desc(p)
            var node = pr
            if !pid.isEmpty { node += "#\(pid)" }
            if !pd.isEmpty { node += "(\(String(pd.prefix(24))))" }
            chain.append(node)
            if pr == "AXWindow" || pr == "AXScrollArea" { break }
            cur = AXHelper.elementAttr(p, kAXParentAttribute)
        }
        return " | AX特征: role=\(role)\(sub.isEmpty ? "" : "/\(sub)") id=\(bid.isEmpty ? "(空)" : bid) frame=\(f) parents=[\(chain.joined(separator: " <- "))]"
    }
}
