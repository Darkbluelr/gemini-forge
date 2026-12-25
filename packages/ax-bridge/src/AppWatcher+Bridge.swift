import Foundation
import AppKit
import ApplicationServices

extension AppWatcher {
    // MARK: - Local AX Bridge 执行原语（供 swarm-dashboard AI Supervisor 调用，全部串行于 scanQueue 零竞态）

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
        if !wins.isEmpty {
            uiLock.lock()
            lastCandidateWindows = wins
            uiLock.unlock()
        }
        return wins
    }

    private func isAuxiliaryNonChatWindow(_ win: AXUIElement) -> Bool {
        let titleLow = AXHelper.normalizeText(AXHelper.title(win)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let auxTitles = [
            "设置", "settings", "偏好设置", "preferences",
            "用量限额", "用量", "usage", "usage limit", "quota",
            "关于 gemini", "about gemini"
        ]
        if auxTitles.contains(where: { titleLow == $0 || titleLow.hasPrefix("\($0) ") || titleLow.contains("用量限额") || titleLow.contains("usage limit") }) {
            return true
        }
        let subrole = AXHelper.subrole(win)
        if !subrole.isEmpty && subrole != (kAXStandardWindowSubrole as String) {
            return true
        }
        return false
    }

    /// 定位目标聊天主窗口（过滤「设置 / 用量限额」等辅助窗，优先匹配目标会话标题）
    private func selectPreferredChatWindow(in windows: [AXUIElement], expectedTitle: String?) -> AXUIElement? {
        let chatWindows = windows.filter { !isAuxiliaryNonChatWindow($0) }
        let pool = chatWindows.isEmpty ? windows : chatWindows
        if let exp = expectedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !exp.isEmpty {
            if let exactWin = pool.first(where: {
                let wt = AXHelper.normalizeText(AXHelper.title($0))
                return AXHelper.windowTitleMatchesConversation(convTitle: exp, windowTitles: [wt])
            }) {
                return exactWin
            }
        }
        return pool.first
    }

    /// 实时读取当前打开会话的 ID 与标题（直读 AXOutline 选中行，不依赖过期的 snapshotUI）
    private func detectLiveOpenConversation(in wins: [AXUIElement]) -> (id: String?, title: String) {
        if let containers = SwarmSidebarScanner.findSidebarContainers(in: wins) {
            let selRows = AXHelper.elementsAttr(containers.outline, kAXSelectedRowsAttribute)
            for row in selRows.prefix(4) {
                var q: [(AXUIElement, Int)] = [(row, 0)]
                var hops = 0
                while let (cur, d) = q.popLast() {
                    hops += 1
                    if hops > 18 { break }
                    let r = AXHelper.role(cur)
                    if DIRECT_BUTTON_ROLES.contains(r) {
                        let cid = AXHelper.identifier(cur)
                        if cid.hasPrefix("sidebar.conversation.") {
                            let desc = AXHelper.desc(cur)
                            let title = AXHelper.title(cur)
                            let parsedTitle = AXHelper.parseSidebarConversation(identifier: cid, description: desc, title: title)?.title ?? title
                            return (cid, parsedTitle)
                        }
                        continue
                    }
                    if d < 4 {
                        for ch in AXHelper.elementsAttr(cur, kAXChildrenAttribute).prefix(8) {
                            q.append((ch, d + 1))
                        }
                    }
                }
            }
            // 若 AXSelectedRows 为空，退回读取可视行中 isSelected == true 的条目
            let vis = SwarmSidebarScanner.readVisibleOutlineEntries(
                outline: containers.outline,
                scrollAreaFrame: containers.scrollArea.flatMap { AXHelper.frame($0) },
                scrollPosition: nil
            )
            if let sel = vis.first(where: { $0.info.isSelected }) {
                return (sel.info.id, sel.info.title)
            }
        }
        let prefWin = selectPreferredChatWindow(in: wins, expectedTitle: nil) ?? wins.first
        let fallbackTitle = prefWin.map { stripGeminiPrefix(AXHelper.normalizeText(AXHelper.title($0))) } ?? ""
        return (nil, fallbackTitle)
    }

    /// 切换会话后检查 SwiftUI 输入区挂载：若首次 inspectActiveChat 未见 composer，在未取消时最多短重试 2 次（250ms, 350ms）
    private func inspectActiveChatWithMountRetry(
        windowsProvider: () -> [AXUIElement],
        expectedTitle: String?,
        switched: Bool,
        isCancelled: () -> Bool
    ) -> (snapshot: GeminiChatTurnSnapshot, windows: [AXUIElement], preferredWindow: AXUIElement?) {
        var liveWins = windowsProvider()
        var targetWin = selectPreferredChatWindow(in: liveWins, expectedTitle: expectedTitle)
        var snap = SwarmChatInspector.inspectActiveChat(in: liveWins, preferredWindow: targetWin)
        if switched && snap.composerTextArea == nil {
            for delayUs: useconds_t in [250_000, 350_000] {
                if isCancelled() || isStopped { break }
                usleep(delayUs)
                if isCancelled() || isStopped { break }
                liveWins = windowsProvider()
                targetWin = selectPreferredChatWindow(in: liveWins, expectedTitle: expectedTitle)
                snap = SwarmChatInspector.inspectActiveChat(in: liveWins, preferredWindow: targetWin)
                if snap.composerTextArea != nil { break }
            }
        }
        return (snap, liveWins, targetWin)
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
        if !cid.isEmpty {
            // 显式指定 conversationId 时严格只按 ID 匹配（兼容带/不带 sidebar.conversation. 前缀），绝不静默退回按同名标题错配另一会话
            return entries.first(where: { $0.info.id == cid || $0.info.id == "sidebar.conversation.\(cid)" })
        }
        let cleanTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return nil }
        let titleLow = cleanTitle.lowercased()
        if let exact = entries.first(where: { $0.info.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == titleLow }) {
            return exact
        }
        // 前缀模糊匹配强制要求双方长度 >= 4，避免 "修复" 等短标题劫持其他会话
        guard titleLow.count >= 4 else { return nil }
        return entries.first(where: {
            let t = $0.info.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return t.count >= 4 && (t.hasPrefix(titleLow) || titleLow.hasPrefix(t))
        })
    }

    private func resolveBridgeTarget(
        in wins: [AXUIElement],
        conversationId: String?,
        title: String?,
        allowScroll: Bool,
        isCancelled: @escaping () -> Bool
    ) -> (entry: DeepSidebarEntry, scrollBar: AXUIElement?)? {
        let cid = (conversationId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasExplicitCid = !cid.isEmpty

        // 极速路径 0：命中 performScan 实时维护的内存缓存（显式传 conversationId 时仅按 ID 查缓存，绝不在缓存内退回按 title 错配！）
        uiLock.lock()
        let cachedInfos = cachedSidebarEntries
        let cachedElems = lastSidebarElements
        let cachedAge = Date().timeIntervalSince(cachedSidebarUpdatedAt)
        uiLock.unlock()

        if !cachedInfos.isEmpty && cachedAge <= 15.0 {
            let cachedDeep: [DeepSidebarEntry] = cachedInfos.compactMap { info in
                guard let elem = cachedElems[info.id] else { return nil }
                return DeepSidebarEntry(info: info, element: elem, scrollPosition: nil)
            }
            if let hit = matchBridgeEntry(in: cachedDeep, conversationId: hasExplicitCid ? cid : nil, title: hasExplicitCid ? nil : title) {
                return (hit, nil)
            }
        }

        if isCancelled() || isStopped { return nil }

        // 快速路径 1：先扫侧边栏可视行（0 漂移），未命中再通过非滚动 kAXRowsAttribute 扫描最多 120 行（绝不拖动滚动条）
        var exposedOffscreenWithoutScroll = false
        if let containers = SwarmSidebarScanner.findSidebarContainers(in: wins) {
            let visibleEntries = SwarmSidebarScanner.readOutlineEntries(
                outline: containers.outline,
                scrollPosition: nil,
                maxRows: 55,
                preferVisibleRowsOnly: true
            )
            if let hit = matchBridgeEntry(in: visibleEntries, conversationId: hasExplicitCid ? cid : nil, title: hasExplicitCid ? nil : title) {
                return (hit, containers.scrollBar)
            }
            let allNonScrollEntries = SwarmSidebarScanner.readOutlineRowsNonScrolling(
                outline: containers.outline,
                scrollPosition: nil,
                maxRows: 120
            )
            if allNonScrollEntries.count > visibleEntries.count {
                exposedOffscreenWithoutScroll = true
            }
            if let hit = matchBridgeEntry(in: allNonScrollEntries, conversationId: hasExplicitCid ? cid : nil, title: hasExplicitCid ? nil : title) {
                return (hit, containers.scrollBar)
            }
        }

        if isCancelled() || isStopped { return nil }

        // 深扫路径 2：仅当 kAXRowsAttribute 未暴露离屏行、显式启用自动滚动且用户空闲时才允许温和滚扫
        let allowProgScroll = allowScroll && !exposedOffscreenWithoutScroll && config.swarmAutoResume.isAutoScrollSidebarEnabled && !isUserActivelyInteracting(with: wins)
        if allowProgScroll && !SwarmLauncherLock.isActive() {
            let deep = SwarmSidebarScanner.collectAllEntries(
                in: wins,
                fallbackEntries: [],
                allowScroll: true,
                ensureStartAtTop: false,
                allowProgrammaticScroll: true,
                targetConversationId: hasExplicitCid ? cid : nil,
                targetTitle: hasExplicitCid ? nil : title,
                isCancelled: { [weak self] in (self?.isStopped ?? true) || isCancelled() },
                isUserInteracting: { [weak self] in self?.isUserActivelyInteracting(with: wins) ?? true }
            )
            if let hit = matchBridgeEntry(in: deep.entries, conversationId: hasExplicitCid ? cid : nil, title: hasExplicitCid ? nil : title) {
                return (hit, deep.scrollBar)
            }
        }
        return nil
    }

    private final class SendableTimeoutBox: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        private var storedResult: BridgeResponse? = nil

        func markTimedOut() {
            lock.lock()
            flag = true
            lock.unlock()
        }
        func isTimedOut() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return flag
        }
        func setResultIfNotTimedOut(_ response: BridgeResponse) {
            lock.lock()
            if !flag {
                storedResult = response
            }
            lock.unlock()
        }
        func takeResult() -> BridgeResponse? {
            lock.lock()
            defer { lock.unlock() }
            return storedResult
        }
    }

    private func runOnScanQueueSync(
        timeoutSec: TimeInterval = 11.0,
        _ block: @escaping (@escaping () -> Bool) -> BridgeResponse
    ) -> BridgeResponse {
        if isStopped || app.isTerminated {
            return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "target_app_unavailable"])
        }
        scanStateLock.lock()
        bridgeWaitersCount += 1
        scanStateLock.unlock()

        let timeoutBox = SendableTimeoutBox()
        let sem = DispatchSemaphore(value: 0)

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
                        let kickDelayMs = (AppWatcher.scanPriority(for: r) == .urgent) ? 0 : 200
                        DispatchQueue.main.async { [weak self] in
                            self?.scheduleScan(reason: r, delayMs: kickDelayMs)
                        }
                    }
                }
                sem.signal()
            }
            if timeoutBox.isTimedOut() { return }

            guard let self = self, !self.isStopped, !self.app.isTerminated else {
                timeoutBox.setResultIfNotTimedOut(BridgeResponse(statusCode: 503, body: ["ok": false, "error": "target_app_unavailable"]))
                return
            }
            let resp = block({ timeoutBox.isTimedOut() })
            if !timeoutBox.isTimedOut() {
                timeoutBox.setResultIfNotTimedOut(resp)
            }
        }
        if sem.wait(timeout: .now() + timeoutSec) == .timedOut {
            timeoutBox.markTimedOut()
            return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "scan_queue_timeout"])
        }
        if timeoutBox.isTimedOut() {
            return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "scan_queue_timeout"])
        }
        return timeoutBox.takeResult() ?? BridgeResponse(statusCode: 500, body: ["ok": false, "error": "empty_bridge_result"])
    }

    private func scheduleBridgeReturn(prevId: String?, prevTitle: String?, targetId: String, returnToPrevious: Bool) {
        guard returnToPrevious else {
            if let existing = self.pendingReturnTarget, existing.source == "bridge" {
                self.pendingReturnTarget = nil
            }
            return
        }
        if let existing = self.pendingReturnTarget {
            // 连续背靠背桥接调用：始终保留用户最初打开的会话，绝不覆盖成上一轮桥接目标；若已回到原会话则直接清空
            if existing.id == targetId {
                self.pendingReturnTarget = nil
                return
            }
            self.pendingReturnTarget = PendingReturnTarget(
                id: existing.id,
                title: existing.title,
                readyAfter: Date().addingTimeInterval(1.2),
                source: existing.source,
                switchedToId: targetId,
                retryCount: 0
            )
        } else {
            guard let pid = prevId, let ptitle = prevTitle, !pid.isEmpty, pid != targetId else { return }
            self.pendingReturnTarget = PendingReturnTarget(
                id: pid,
                title: ptitle,
                readyAfter: Date().addingTimeInterval(1.2),
                source: "bridge",
                switchedToId: targetId,
                retryCount: 0
            )
        }
        DispatchQueue.main.async { [weak self] in
            self?.scheduleScan(reason: "bridge_return_previous", delayMs: 1300)
        }
    }

    func bridgeListSidebar(allowScroll: Bool) -> BridgeResponse {
        // 零阻塞快速路径：默认直读 performScan 刷新的完整侧边栏内存缓存（<1ms 响应，并与全链路共用 captureInputGuardSnapshot 单一快照口径）
        if !allowScroll {
            uiLock.lock()
            let cached = cachedSidebarEntries
            let cachedPartial = cachedSidebarIsPartial
            let updatedAt = cachedSidebarUpdatedAt
            let openIdCached = cachedOpenId
            let openTitleCached = cachedOpenTitle
            let cachedWins = lastCandidateWindows
            uiLock.unlock()

            let cacheAge = Date().timeIntervalSince(updatedAt)
            if !cached.isEmpty && cacheAge <= 12.0 {
                let isActive = app.isActive
                let fgElapsed = currentForegroundActiveElapsed(appIsActive: isActive, now: Date())
                let guardSnap = AXHelper.captureInputGuardSnapshot(
                    graceSeconds: keyboardGuardSeconds(),
                    appIsActive: isActive,
                    idleBeforeSwitchMs: config.idleBeforeSwitchMs,
                    foregroundIdleBeforeSwitchMs: config.foregroundIdleBeforeSwitchMs,
                    respectForegroundGuard: true,
                    foregroundActiveElapsed: fgElapsed,
                    candidateWindows: cachedWins,
                    ownerPid: pid,
                    checkDraft: false
                )
                let launcherBusy = SwarmLauncherLock.isActive()
                return BridgeResponse(statusCode: 200, body: [
                    "ok": true,
                    "cached": true,
                    "gemini_pid": Int(self.pid),
                    "sidebar_partial": cachedPartial,
                    "cache_age_ms": Int(cacheAge * 1000.0),
                    "open_conversation_id": openIdCached,
                    "open_conversation_title": String(openTitleCached.prefix(160)),
                    "user_interacting": guardSnap.userInteracting,
                    "keyboard_active": guardSnap.keyboardActive,
                    "voice_active": guardSnap.voiceActive,
                    "cursor_over_visible_window": guardSnap.cursorOverVisibleWindow,
                    "has_unsent_draft": guardSnap.hasUnsentDraft,
                    "idle_seconds": round(guardSnap.idleSeconds * 10.0) / 10.0,
                    "input_guard_reason": guardSnap.reason,
                    "launcher_lock_active": launcherBusy,
                    "entries": cached.prefix(50).map { self.serializeSidebarEntry($0) }
                ])
            }
        }

        return runOnScanQueueSync { [weak self] isCancelled in
            guard let self = self else {
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "watcher_deallocated"])
            }
            let wins = self.collectLiveWindows()
            guard !wins.isEmpty else {
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "no_target_windows"])
            }
            let winTitles = wins.map { AXHelper.normalizeText(AXHelper.title($0)) }
            let isActive = self.app.isActive
            let fgElapsed = self.currentForegroundActiveElapsed(appIsActive: isActive, now: Date())
            let guardSnap = AXHelper.captureInputGuardSnapshot(
                graceSeconds: self.keyboardGuardSeconds(),
                appIsActive: isActive,
                idleBeforeSwitchMs: self.config.idleBeforeSwitchMs,
                foregroundIdleBeforeSwitchMs: self.config.foregroundIdleBeforeSwitchMs,
                respectForegroundGuard: true,
                foregroundActiveElapsed: fgElapsed,
                candidateWindows: wins,
                ownerPid: self.pid,
                checkDraft: true
            )
            let launcherBusy = SwarmLauncherLock.isActive()

            let scanned = SwarmSidebarScanner.collectAllEntries(
                in: wins,
                fallbackEntries: [],
                allowScroll: allowScroll && !launcherBusy,
                ensureStartAtTop: false,
                allowProgrammaticScroll: allowScroll && self.config.swarmAutoResume.isAutoScrollSidebarEnabled && !launcherBusy && !guardSnap.userInteracting,
                targetConversationId: nil,
                targetTitle: nil,
                isCancelled: { [weak self] in (self?.isStopped ?? true) || isCancelled() },
                isUserInteracting: { [weak self] in self?.isUserActivelyInteracting(with: wins) ?? true }
            )
            let pairs = scanned.entries.map { ($0.info, $0.element) }
            let openId = self.findOpenConversationId(in: pairs, windowTitles: winTitles)
            let openTitle = scanned.entries.first(where: { $0.info.isSelected })?.info.title
                ?? self.stripGeminiPrefix(winTitles.first ?? "")

            let scannedInfos = scanned.entries.map { $0.info }
            let cancelledNow = self.isStopped || isCancelled()
            if !scannedInfos.isEmpty && !cancelledNow {
                var elemMap: [String: AXUIElement] = [:]
                for e in scanned.entries {
                    elemMap[e.info.id] = e.element
                }
                self.uiLock.lock()
                self.cachedSidebarEntries = Array(scannedInfos.prefix(60))
                self.cachedSidebarIsPartial = false
                self.cachedSidebarUpdatedAt = Date()
                self.cachedOpenId = openId ?? ""
                self.cachedOpenTitle = openTitle
                self.lastSidebarElements = elemMap
                self.uiLock.unlock()
                self.updateUISnapshot(
                    currentOpenId: .some(openId),
                    currentOpenTitle: openTitle,
                    titleById: nil,
                    sidebarCollapsed: nil
                )
            }

            return BridgeResponse(statusCode: 200, body: [
                "ok": true,
                "gemini_pid": Int(self.pid),
                "cached": false,
                "sidebar_partial": cancelledNow,
                "open_conversation_id": openId ?? "",
                "open_conversation_title": String(openTitle.prefix(160)),
                "user_interacting": guardSnap.userInteracting,
                "keyboard_active": guardSnap.keyboardActive,
                "voice_active": guardSnap.voiceActive,
                "cursor_over_visible_window": guardSnap.cursorOverVisibleWindow,
                "has_unsent_draft": guardSnap.hasUnsentDraft,
                "idle_seconds": round(guardSnap.idleSeconds * 10.0) / 10.0,
                "input_guard_reason": guardSnap.reason,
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
        return runOnScanQueueSync { [weak self] isCancelled in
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
            let liveOpenBefore = self.detectLiveOpenConversation(in: wins)
            let uiSnap = self.snapshotUI()
            let prevId = liveOpenBefore.id ?? uiSnap.currentOpenId
            let prevTitle = !liveOpenBefore.title.isEmpty ? liveOpenBefore.title : uiSnap.currentOpenTitle

            guard let resolved = self.resolveBridgeTarget(
                in: wins,
                conversationId: conversationId,
                title: title,
                allowScroll: allowScroll,
                isCancelled: isCancelled
            ) else {
                return BridgeResponse(statusCode: 404, body: ["ok": false, "error": "conversation_not_found"])
            }
            if isCancelled() {
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "scan_queue_timeout"])
            }
            let entry = resolved.entry
            let explicitCid = (conversationId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            // 显式传入 conversationId 时严禁仅靠同名窗口标题短路判定 alreadyOpen，必须核验实时选中 ID 或 entry.isSelected
            let alreadyOpen: Bool = {
                if !explicitCid.isEmpty {
                    if let liveId = liveOpenBefore.id, !liveId.isEmpty {
                        return liveId == entry.info.id
                    }
                    return entry.info.isSelected
                }
                return entry.info.isSelected || AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: winTitles)
            }()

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
            } else if !returnToPrevious {
                self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: false)
            }

            if isCancelled() {
                if switched {
                    self.invalidateSidebarCache()
                    self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: returnToPrevious)
                }
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "scan_queue_timeout"])
            }

            let liveWinsAfter = self.collectLiveWindows()
            let liveTitles = liveWinsAfter.map { AXHelper.normalizeText(AXHelper.title($0)) }
            if switched {
                let liveOpenAfter = self.detectLiveOpenConversation(in: liveWinsAfter)
                let idVerified = !explicitCid.isEmpty && (liveOpenAfter.id == entry.info.id)
                let idConflict = !explicitCid.isEmpty && (liveOpenAfter.id != nil && liveOpenAfter.id != entry.info.id)
                let titleMatches = AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: liveTitles)
                if idConflict || (!idVerified && !titleMatches) {
                    self.invalidateSidebarCache()
                    self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: returnToPrevious)
                    return BridgeResponse(statusCode: 409, body: ["ok": false, "error": "window_title_mismatch", "entry": self.serializeSidebarEntry(entry.info)])
                }
            }

            let inspected = self.inspectActiveChatWithMountRetry(
                windowsProvider: { [weak self] in self?.collectLiveWindows() ?? liveWinsAfter },
                expectedTitle: entry.info.title,
                switched: switched,
                isCancelled: isCancelled
            )
            let chatSnap = inspected.snapshot
            let hard = SwarmResumeJudge.hardPreFilterSnapshot(chatSnap)
            if switched {
                self.invalidateSidebarCache()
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

        return runOnScanQueueSync { [weak self] isCancelled in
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
            let liveOpenBefore = self.detectLiveOpenConversation(in: wins)
            let uiSnap = self.snapshotUI()
            let prevId = liveOpenBefore.id ?? uiSnap.currentOpenId
            let prevTitle = !liveOpenBefore.title.isEmpty ? liveOpenBefore.title : uiSnap.currentOpenTitle

            guard let resolved = self.resolveBridgeTarget(
                in: wins,
                conversationId: conversationId,
                title: title,
                allowScroll: true,
                isCancelled: isCancelled
            ) else {
                return BridgeResponse(statusCode: 404, body: ["ok": false, "error": "conversation_not_found"])
            }
            if isCancelled() {
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "scan_queue_timeout"])
            }
            let entry = resolved.entry
            if self.config.isConversationExcluded(id: entry.info.id, title: entry.info.title) {
                return BridgeResponse(statusCode: 403, body: ["ok": false, "error": "conversation_excluded"])
            }

            let explicitCid = (conversationId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let alreadyOpen: Bool = {
                if !explicitCid.isEmpty {
                    if let liveId = liveOpenBefore.id, !liveId.isEmpty {
                        return liveId == entry.info.id
                    }
                    return entry.info.isSelected
                }
                return entry.info.isSelected || AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: winTitles)
            }()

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
            } else if !returnToPrevious {
                self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: false)
            }

            if isCancelled() {
                if switched {
                    self.invalidateSidebarCache()
                    self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: returnToPrevious)
                }
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "scan_queue_timeout"])
            }

            let liveWinsAfter = self.collectLiveWindows()
            let liveTitles = liveWinsAfter.map { AXHelper.normalizeText(AXHelper.title($0)) }
            let liveOpenAfter = self.detectLiveOpenConversation(in: liveWinsAfter)
            let idVerified = !explicitCid.isEmpty && (liveOpenAfter.id == entry.info.id)
            let idConflict = !explicitCid.isEmpty && (liveOpenAfter.id != nil && liveOpenAfter.id != entry.info.id)
            let titleMatches = AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: liveTitles)
            if idConflict || (!idVerified && !titleMatches) {
                if switched {
                    self.invalidateSidebarCache()
                    self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: returnToPrevious)
                }
                return BridgeResponse(statusCode: 409, body: ["ok": false, "error": "window_title_mismatch"])
            }

            let inspected = self.inspectActiveChatWithMountRetry(
                windowsProvider: { [weak self] in self?.collectLiveWindows() ?? liveWinsAfter },
                expectedTitle: entry.info.title,
                switched: switched,
                isCancelled: isCancelled
            )
            let chatSnap = inspected.snapshot
            let targetWin = inspected.preferredWindow
            let currentWins = inspected.windows

            if isCancelled() {
                if switched {
                    self.invalidateSidebarCache()
                    self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: returnToPrevious)
                }
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "scan_queue_timeout"])
            }
            if chatSnap.isStreaming {
                if switched {
                    self.invalidateSidebarCache()
                    self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: returnToPrevious)
                }
                return BridgeResponse(statusCode: 409, body: ["ok": false, "error": "already_streaming"])
            }
            if !chatSnap.composerDraftEmpty {
                if switched {
                    self.invalidateSidebarCache()
                    self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: returnToPrevious)
                }
                return BridgeResponse(statusCode: 409, body: ["ok": false, "error": "composer_not_empty"])
            }
            if let hard = SwarmResumeJudge.hardPreFilterSnapshot(chatSnap) {
                if switched {
                    self.invalidateSidebarCache()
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
                in: currentWins,
                dryRun: dryRun || self.config.dryRun,
                preferredWindow: targetWin,
                existingSnapshot: chatSnap,
                isCancelled: { [weak self] in isCancelled() || (self?.isStopped ?? true) }
            )
            self.invalidateSidebarCache()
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
        return runOnScanQueueSync { [weak self] isCancelled in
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
            let liveOpenBefore = self.detectLiveOpenConversation(in: wins)
            let uiSnap = self.snapshotUI()
            let prevId = liveOpenBefore.id ?? uiSnap.currentOpenId
            let prevTitle = !liveOpenBefore.title.isEmpty ? liveOpenBefore.title : uiSnap.currentOpenTitle

            guard let resolved = self.resolveBridgeTarget(
                in: wins,
                conversationId: conversationId,
                title: title,
                allowScroll: true,
                isCancelled: isCancelled
            ) else {
                return BridgeResponse(statusCode: 404, body: ["ok": false, "error": "conversation_not_found"])
            }
            if isCancelled() {
                return BridgeResponse(statusCode: 503, body: ["ok": false, "error": "scan_queue_timeout"])
            }
            let entry = resolved.entry
            let explicitCid = (conversationId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let alreadyOpen: Bool = {
                if !explicitCid.isEmpty {
                    if let liveId = liveOpenBefore.id, !liveId.isEmpty {
                        return liveId == entry.info.id
                    }
                    return entry.info.isSelected
                }
                return entry.info.isSelected || AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: winTitles)
            }()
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
            } else if !returnToPrevious {
                self.scheduleBridgeReturn(prevId: prevId, prevTitle: prevTitle, targetId: entry.info.id, returnToPrevious: false)
            }

            let liveWins = self.collectLiveWindows()
            let targetWin = self.selectPreferredChatWindow(in: liveWins, expectedTitle: entry.info.title)
            let chatSnap = SwarmChatInspector.inspectActiveChat(in: liveWins, preferredWindow: targetWin)
            let hard = SwarmResumeJudge.hardPreFilterSnapshot(chatSnap)
            self.invalidateSidebarCache()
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
